import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

import {
  SHEETS_HEADERS,
  computeSheetsBackoffMs,
  signAppsScriptEnvelope,
} from "../supabase/functions/_shared/sheets_sync.ts";

const REPO_ROOT = path.resolve(import.meta.dirname, "..");
const APPS_SCRIPT_CODE = fs.readFileSync(
  path.join(REPO_ROOT, "supabase/apps-script/attendance_sync.gs"),
  "utf8",
);
const SYNC_FN_CODE = fs.readFileSync(
  path.join(REPO_ROOT, "supabase/functions/sync-arrival-sheets/index.ts"),
  "utf8",
);

function createAppsScriptHarness({ secret = "test-shared-secret-32-bytes-long", lockAvailable = true } = {}) {
  const sheetData = []; // 0-indexed rows
  const hiddenColumns = new Set();
  const formats = [];
  const cacheMap = new Map();
  let lockHeld = false;

  const mockSheet = {
    getLastRow: () => sheetData.length,
    hideColumns: (col) => hiddenColumns.add(col),
    getRange: (row, col, numRows, numCols) => ({
      setNumberFormat: (fmt) => formats.push({ row, col, numRows, numCols, fmt }),
      getValues: () => {
        const out = [];
        for (let r = 0; r < numRows; r++) {
          const rowArr = sheetData[row - 1 + r] || [];
          const slice = [];
          for (let c = 0; c < numCols; c++) {
            slice.push(rowArr[col - 1 + c] ?? "");
          }
          out.push(slice);
        }
        return out;
      },
      setValues: (vals) => {
        for (let r = 0; r < vals.length; r++) {
          const targetIdx = row - 1 + r;
          while (sheetData.length <= targetIdx) sheetData.push([]);
          for (let c = 0; c < vals[r].length; c++) {
            sheetData[targetIdx][col - 1 + c] = vals[r][c];
          }
        }
      },
    }),
  };

  const mockSpreadsheet = {
    getSheetByName: (name) => (name === "Fest Check-ins" ? mockSheet : null),
    insertSheet: () => mockSheet,
  };

  const sandbox = {
    console,
    Math,
    Date,
    JSON,
    Number,
    String,
    Array,
    RegExp,
    Object,
    PropertiesService: {
      getScriptProperties: () => ({
        getProperty: (k) => (k === "SYNC_SECRET" ? secret : ""),
      }),
    },
    CacheService: {
      getScriptCache: () => ({
        get: (k) => cacheMap.get(k) ?? null,
        put: (k, v) => cacheMap.set(k, v),
      }),
    },
    LockService: {
      getScriptLock: () => ({
        tryLock: () => {
          if (!lockAvailable || lockHeld) return false;
          lockHeld = true;
          return true;
        },
        releaseLock: () => {
          lockHeld = false;
        },
      }),
    },
    Utilities: {
      Charset: { UTF_8: "utf8" },
      computeHmacSha256Signature: (data, key) => {
        const buf = crypto.createHmac("sha256", key).update(data, "utf8").digest();
        // Apps Script returns signed bytes (-128..127)
        return Array.from(buf).map((b) => (b > 127 ? b - 256 : b));
      },
    },
    ContentService: {
      MimeType: { JSON: "application/json" },
      createTextOutput: (txt) => ({
        setMimeType: () => ({ body: JSON.parse(txt), raw: txt }),
      }),
    },
    SpreadsheetApp: {
      openById: () => mockSpreadsheet,
      getActiveSpreadsheet: () => mockSpreadsheet,
    },
  };

  vm.createContext(sandbox);
  vm.runInContext(APPS_SCRIPT_CODE, sandbox);

  const post = (bodyObj) => {
    const res = sandbox.doPost({
      postData: { contents: typeof bodyObj === "string" ? bodyObj : JSON.stringify(bodyObj) },
    });
    return res.body;
  };

  return { post, sheetData, hiddenColumns, formats, setLockHeld: (v) => { lockHeld = v; } };
}

const SAMPLE_RECORD_1 = {
  arrival_checkin_id: "550e8400-e29b-41d4-a716-446655440001",
  participant_name: "Asha Nair",
  participant_code: "SRI27-1001",
  registration_ids: "11111111-1111-4111-8111-111111111001",
  event_names: "CODEX",
  team_name: null,
  checked_in_at: "2027-01-08T04:30:15Z",
  source: "spot",
};

const SAMPLE_RECORD_2 = {
  arrival_checkin_id: "550e8400-e29b-41d4-a716-446655440002",
  participant_name: "=EVIL()",
  participant_code: "SRI27-1002",
  registration_ids: "11111111-1111-4111-8111-111111111002",
  event_names: "CODERUSH",
  team_name: "",
  checked_in_at: "2027-01-08T05:00:00Z",
  source: "qr",
};

test("1. Valid HMAC envelope from Supabase helper is accepted and appends with hidden col I", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });
  const env = await signAppsScriptEnvelope({
    secret,
    records: [SAMPLE_RECORD_1, SAMPLE_RECORD_2],
  });

  const res = harness.post(env);
  assert.deepEqual(res, { ok: true, updated: 0, appended: 2 });
  assert.deepEqual(harness.sheetData[0], [...SHEETS_HEADERS]);
  assert.equal(harness.sheetData.length, 3);
  assert.equal(harness.sheetData[1][0], "Asha Nair");
  assert.equal(harness.sheetData[1][7], "Spot Registration");
  assert.equal(harness.sheetData[1][8], SAMPLE_RECORD_1.arrival_checkin_id);
  // Formula injection sanitized + plain text format applied
  assert.equal(harness.sheetData[2][0], "'=EVIL()");
  assert.equal(harness.sheetData[2][7], "QR");
  assert.ok(harness.hiddenColumns.has(9));
  assert.ok(harness.formats.every((f) => f.fmt === "@"));
});

test("2. Invalid signature, expired timestamp, replay, and missing secret are rejected", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  // Invalid signature
  const badSig = await signAppsScriptEnvelope({ secret, records: [SAMPLE_RECORD_1] });
  badSig.signature = "0".repeat(64);
  assert.deepEqual(harness.post(badSig), { ok: false, error: "Invalid signature" });

  // Expired timestamp
  const expired = await signAppsScriptEnvelope({
    secret,
    records: [SAMPLE_RECORD_1],
    timestamp: Math.floor(Date.now() / 1000) - 600,
  });
  assert.deepEqual(harness.post(expired), { ok: false, error: "Expired or invalid timestamp" });

  // Replay rejection
  const valid = await signAppsScriptEnvelope({ secret, records: [SAMPLE_RECORD_1], nonce: "nonce-replay-1" });
  assert.equal(harness.post(valid).ok, true);
  assert.deepEqual(harness.post(valid), { ok: false, error: "Replayed request rejected" });

  // Missing SYNC_SECRET
  const noSecretHarness = createAppsScriptHarness({ secret: "" });
  const resNoSecret = noSecretHarness.post(valid);
  assert.deepEqual(resNoSecret, { ok: false, error: "SYNC_SECRET is not configured" });
});

test("3. Duplicate UUID updates existing row in place and never appends duplicate", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  const env1 = await signAppsScriptEnvelope({ secret, records: [SAMPLE_RECORD_1] });
  assert.deepEqual(harness.post(env1), { ok: true, updated: 0, appended: 1 });

  const updatedRec = { ...SAMPLE_RECORD_1, event_names: "CODEX, INQUIZITIVE" };
  const env2 = await signAppsScriptEnvelope({ secret, records: [updatedRec] });
  assert.deepEqual(harness.post(env2), { ok: true, updated: 1, appended: 0 });
  assert.equal(harness.sheetData.length, 2); // header + 1 row
  assert.equal(harness.sheetData[1][3], "CODEX, INQUIZITIVE");
});

test("4. Malformed payload and concurrent lock contention fail safely", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  // Invalid UUID
  const badUuid = await signAppsScriptEnvelope({
    secret,
    records: [{ ...SAMPLE_RECORD_1, arrival_checkin_id: "not-a-uuid" }],
  });
  const resUuid = harness.post(badUuid);
  assert.equal(resUuid.ok, false);
  assert.match(resUuid.error, /Invalid arrival_checkin_id UUID/);

  // Malformed JSON envelope
  assert.equal(harness.post("{not json").ok, false);

  // Concurrent lock held
  harness.setLockHeld(true);
  const envLock = await signAppsScriptEnvelope({ secret, records: [SAMPLE_RECORD_1] });
  assert.deepEqual(harness.post(envLock), { ok: false, error: "Lock timeout, please retry" });
});

test("5. sync-arrival-sheets removes service-account auth, checks body.ok === true, and preserves retry logic", () => {
  assert.doesNotMatch(SYNC_FN_CODE, /GOOGLE_SERVICE_ACCOUNT_JSON|getGoogleAccessToken|sheets\.googleapis\.com/);
  assert.match(SYNC_FN_CODE, /GOOGLE_APPS_SCRIPT_URL/);
  assert.match(SYNC_FN_CODE, /GOOGLE_APPS_SCRIPT_SECRET/);
  assert.match(SYNC_FN_CODE, /signAppsScriptEnvelope/);
  assert.match(SYNC_FN_CODE, /redirect:\s*"follow"/);
  assert.match(SYNC_FN_CODE, /body\.ok !== true/);
  assert.match(SYNC_FN_CODE, /fn_claim_sheets_sync_batch/);
  assert.match(SYNC_FN_CODE, /\.eq\("claimed_by", workerId\)/);
  assert.match(SYNC_FN_CODE, /computeSheetsBackoffMs/);
  assert.equal(computeSheetsBackoffMs(1), 30_000);
  assert.equal(computeSheetsBackoffMs(2), 60_000);
});

test("6. Worksheet is pinned strictly to 'Fest Check-ins' (accepts match/omitted, rejects others)", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  // 1. Explicit 'Fest Check-ins' is accepted
  const envAllowed = await signAppsScriptEnvelope({
    secret,
    records: [SAMPLE_RECORD_1],
    worksheetName: "Fest Check-ins",
  });
  assert.deepEqual(harness.post(envAllowed), { ok: true, updated: 0, appended: 1 });

  // 2. Different worksheet name is rejected without modifying sheet
  const envOther = await signAppsScriptEnvelope({
    secret,
    records: [SAMPLE_RECORD_2],
    worksheetName: "Other Tab",
  });
  assert.deepEqual(harness.post(envOther), { ok: false, error: "Unsupported worksheet name" });
  assert.equal(harness.sheetData.length, 2); // still header + 1 row

  // 3. Omitted worksheet safely defaults to 'Fest Check-ins'
  const ts = Math.floor(Date.now() / 1000);
  const nonce = "nonce-omitted-worksheet-1";
  const payloadJson = JSON.stringify({
    headers: [...SHEETS_HEADERS],
    rows: [{ ...SAMPLE_RECORD_2, values: [
      SAMPLE_RECORD_2.participant_name,
      SAMPLE_RECORD_2.participant_code,
      SAMPLE_RECORD_2.registration_ids,
      SAMPLE_RECORD_2.event_names,
      "",
      "2027-01-08",
      "10:30:00",
      "QR",
      SAMPLE_RECORD_2.arrival_checkin_id,
    ] }],
  });
  const sig = crypto
    .createHmac("sha256", secret)
    .update(`${ts}\n${nonce}\n${payloadJson}`, "utf8")
    .digest("hex");
  assert.deepEqual(
    harness.post({ timestamp: ts, nonce, payload_json: payloadJson, signature: sig }),
    { ok: true, updated: 0, appended: 1 },
  );
  assert.equal(harness.sheetData.length, 3);
  // Legacy 9-column row defaults Column J ('Team Member Names') to ''
  assert.equal(harness.sheetData[2].length, 10);
  assert.equal(harness.sheetData[2][9], "");
});

test("7. Apps Script syncs Team Member Names in Column J, updates in place, and sanitizes formulas", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  // Initial sync for 2-member team
  const recTeam2 = {
    ...SAMPLE_RECORD_1,
    participant_name: "Arun",
    team_member_names: "Rahul",
  };
  const env1 = await signAppsScriptEnvelope({ secret, records: [recTeam2] });
  assert.deepEqual(harness.post(env1), { ok: true, updated: 0, appended: 1 });
  assert.deepEqual(harness.sheetData[0], [...SHEETS_HEADERS]);
  assert.equal(harness.sheetData[1][9], "Rahul");
  assert.ok(harness.hiddenColumns.has(9)); // Column I UUID still hidden

  // Duplicate UUID update populates 5-member list in place without adding a duplicate row
  const recTeam5 = {
    ...recTeam2,
    team_member_names: "Amal, Joel, Alan, Nived",
  };
  const env2 = await signAppsScriptEnvelope({ secret, records: [recTeam5] });
  assert.deepEqual(harness.post(env2), { ok: true, updated: 1, appended: 0 });
  assert.equal(harness.sheetData.length, 2);
  assert.equal(harness.sheetData[1][9], "Amal, Joel, Alan, Nived");

  // Formula-injection attempt in Team Member Names is escaped and written as plain text
  const recFormula = {
    ...SAMPLE_RECORD_2,
    arrival_checkin_id: "550e8400-e29b-41d4-a716-446655440009",
    participant_name: "Akash",
    team_member_names: "=cmd|' /C calc'!A0",
  };
  const env3 = await signAppsScriptEnvelope({ secret, records: [recFormula] });
  assert.deepEqual(harness.post(env3), { ok: true, updated: 0, appended: 1 });
  assert.equal(harness.sheetData[2][9], "'=cmd|' /C calc'!A0");
  assert.ok(harness.formats.every((f) => f.fmt === "@"));
});

test("8. Safe backfill mode (update_only_column_j) updates ONLY Column J and preserves Columns A:I", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });

  // Seed a historical row with ORIGINAL values in Columns A:I
  const envInitial = await signAppsScriptEnvelope({
    secret,
    records: [{
      ...SAMPLE_RECORD_1,
      participant_name: "Original Name",
      event_names: "ORIGINAL EVENT",
      team_member_names: "",
    }],
  });
  assert.deepEqual(harness.post(envInitial), { ok: true, updated: 0, appended: 1 });
  const originalColsAToI = harness.sheetData[1].slice(0, 9);

  // Backfill payload changes A/D AND sets J, with an unknown UUID that must be skipped
  const ts = Math.floor(Date.now() / 1000);
  const nonce = "nonce-backfill-col-j-only";
  const payloadJson = JSON.stringify({
    worksheet: "Fest Check-ins",
    update_only_column_j: true,
    headers: [...SHEETS_HEADERS],
    rows: [
      {
        arrival_checkin_id: SAMPLE_RECORD_1.arrival_checkin_id,
        participant_name: "MUTATED NAME SHOULD NOT WRITE",
        event_names: "MUTATED EVENT SHOULD NOT WRITE",
        registration_ids: SAMPLE_RECORD_1.registration_ids,
        team_member_names: "Rahul, Joel",
        values: [
          "MUTATED NAME SHOULD NOT WRITE",
          "SRI27-9999",
          SAMPLE_RECORD_1.registration_ids,
          "MUTATED EVENT SHOULD NOT WRITE",
          "MUTATED TEAM",
          "2099-01-01",
          "23:59:59",
          "Spot Registration",
          SAMPLE_RECORD_1.arrival_checkin_id,
          "Rahul, Joel",
        ],
      },
      {
        arrival_checkin_id: "550e8400-e29b-41d4-a716-446655440999",
        team_member_names: "Ghost",
        values: ["", "", "", "", "", "", "", "", "550e8400-e29b-41d4-a716-446655440999", "Ghost"],
      },
    ],
  });
  const sig = crypto
    .createHmac("sha256", secret)
    .update(`${ts}\n${nonce}\n${payloadJson}`, "utf8")
    .digest("hex");
  const res = harness.post({ timestamp: ts, nonce, payload_json: payloadJson, signature: sig });
  assert.deepEqual(res, { ok: true, updated: 1, appended: 0, skipped: 1 });
  assert.equal(harness.sheetData.length, 2); // no new row appended
  assert.deepEqual(harness.sheetData[1].slice(0, 9), originalColsAToI); // Columns A:I untouched!
  assert.equal(harness.sheetData[1][9], "Rahul, Joel"); // Column J populated!
});

test("9. Event-wise sync repairs legacy combined row into separate rows and blocks legacy overwrite", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });
  const arrId = "55e37885-da3b-400a-b8aa-275565488fc2";
  const regCoderush = "f8c0090d-5348-4833-b9e2-8f9ec4e22c02";
  const regCodex = "e3932e6b-7d31-4c7d-bb9c-449824b7963a";

  // Seed legacy combined Nived-style row (comma-separated registration IDs in Col C)
  const legacyEnv = await signAppsScriptEnvelope({
    secret,
    records: [{
      arrival_checkin_id: arrId,
      participant_name: "Nived K P",
      participant_code: "SRI27-1028",
      registration_ids: `${regCoderush}, ${regCodex}`,
      event_names: "CODERUSH, CODEX",
      team_member_names: "Ansel, Abhiram",
      checked_in_at: "2026-12-31T07:43:46.694597Z",
      source: "spot",
    }],
  });
  assert.deepEqual(harness.post(legacyEnv), { ok: true, updated: 0, appended: 1 });
  assert.equal(harness.sheetData.length, 2);

  // Event-wise sync converts row 2 -> CODERUSH/Ansel, appends row 3 -> CODEX/Abhiram
  const eventWiseEnv = await signAppsScriptEnvelope({
    secret,
    records: [
      {
        arrival_checkin_id: arrId,
        participant_name: "Nived K P",
        participant_code: "SRI27-1028",
        registration_ids: regCoderush,
        event_names: "CODERUSH",
        team_member_names: "Ansel",
        checked_in_at: "2026-12-31T07:43:46.694597Z",
        source: "spot",
      },
      {
        arrival_checkin_id: arrId,
        participant_name: "Nived K P",
        participant_code: "SRI27-1028",
        registration_ids: regCodex,
        event_names: "CODEX",
        team_member_names: "Abhiram",
        checked_in_at: "2026-12-31T07:43:46.694597Z",
        source: "spot",
      },
    ],
  });
  assert.deepEqual(harness.post(eventWiseEnv), { ok: true, updated: 1, appended: 1 });
  assert.equal(harness.sheetData.length, 3); // header + 2 event rows
  assert.equal(harness.sheetData[1][2], regCoderush);
  assert.equal(harness.sheetData[1][3], "CODERUSH");
  assert.equal(harness.sheetData[1][9], "Ansel");
  assert.equal(harness.sheetData[2][2], regCodex);
  assert.equal(harness.sheetData[2][3], "CODEX");
  assert.equal(harness.sheetData[2][9], "Abhiram");
  // Same festival check-in date/time/method preserved on both rows
  assert.equal(harness.sheetData[1][5], harness.sheetData[2][5]);
  assert.equal(harness.sheetData[1][6], harness.sheetData[2][6]);
  assert.equal(harness.sheetData[1][7], harness.sheetData[2][7]);

  // Repeated sync updates both rows in place with zero duplicates
  const repeatEnv = await signAppsScriptEnvelope({
    secret,
    records: [
      {
        arrival_checkin_id: arrId,
        participant_name: "Nived K P",
        participant_code: "SRI27-1028",
        registration_ids: regCoderush,
        event_names: "CODERUSH",
        team_member_names: "Ansel",
        checked_in_at: "2026-12-31T07:43:46.694597Z",
        source: "spot",
      },
      {
        arrival_checkin_id: arrId,
        participant_name: "Nived K P",
        participant_code: "SRI27-1028",
        registration_ids: regCodex,
        event_names: "CODEX",
        team_member_names: "Abhiram",
        checked_in_at: "2026-12-31T07:43:46.694597Z",
        source: "spot",
      },
    ],
  });
  assert.deepEqual(harness.post(repeatEnv), { ok: true, updated: 2, appended: 0 });
  assert.equal(harness.sheetData.length, 3);

  // Legacy combined payload is REJECTED (skipped) once event-wise rows exist
  const staleLegacyEnv = await signAppsScriptEnvelope({
    secret,
    records: [{
      arrival_checkin_id: arrId,
      participant_name: "Nived K P",
      participant_code: "SRI27-1028",
      registration_ids: `${regCoderush}, ${regCodex}`,
      event_names: "CODERUSH, CODEX",
      team_member_names: "Ansel, Abhiram",
      checked_in_at: "2026-12-31T07:43:46.694597Z",
      source: "spot",
    }],
  });
  assert.deepEqual(harness.post(staleLegacyEnv), { ok: true, updated: 0, appended: 0, skipped: 1 });
  assert.equal(harness.sheetData.length, 3);
  assert.equal(harness.sheetData[1][3], "CODERUSH");
  assert.equal(harness.sheetData[2][3], "CODEX");
});

test("10. Exact production legacy row (Col C = participant code SRI27-1028) & blank-reg conversion", async () => {
  const secret = "test-shared-secret-32-bytes-long";
  const harness = createAppsScriptHarness({ secret });
  const arrId = "55e37885-da3b-400a-b8aa-275565488fc2";
  const regCoderush = "f8c0090d-5348-4833-b9e2-8f9ec4e22c02";
  const regCodex = "e3932e6b-7d31-4c7d-bb9c-449824b7963a";

  // Seed EXACT production Row 4 format where Column C is 'SRI27-1028' (not a UUID)
  harness.sheetData.push([...SHEETS_HEADERS]);
  harness.sheetData.push([
    "Nived K P",
    "SRI27-1028",
    "SRI27-1028", // participant code in Column C!
    "CODERUSH",
    "",
    "2026-12-31",
    "13:13:46",
    "Spot Registration",
    arrId,
    "Ansel, Abhiram",
  ]);

  // Also seed a participant who initially checked in with NO registration (blank Col C)
  const arrNoReg = "550e8400-e29b-41d4-a716-4466554400aa";
  const regLater = "11111111-2222-3333-4444-555555555555";
  harness.sheetData.push([
    "Solo Later",
    "SRI27-1099",
    "",
    "",
    "",
    "2026-12-31",
    "13:20:00",
    "QR",
    arrNoReg,
    "",
  ]);

  const records = [
    {
      arrival_checkin_id: arrId,
      participant_name: "Nived K P",
      participant_code: "SRI27-1028",
      registration_ids: regCoderush,
      event_names: "CODERUSH",
      team_name: "",
      checkin_date_ist: "2026-12-31",
      checkin_time_ist: "13:13:46",
      checkin_method: "Spot Registration",
      team_member_names: "Ansel",
    },
    {
      arrival_checkin_id: arrId,
      participant_name: "Nived K P",
      participant_code: "SRI27-1028",
      registration_ids: regCodex,
      event_names: "CODEX",
      team_name: "",
      checkin_date_ist: "2026-12-31",
      checkin_time_ist: "13:13:46",
      checkin_method: "Spot Registration",
      team_member_names: "Abhiram",
    },
    {
      arrival_checkin_id: arrNoReg,
      participant_name: "Solo Later",
      participant_code: "SRI27-1099",
      registration_ids: regLater,
      event_names: "INQUIZITIVE",
      team_name: "",
      checkin_date_ist: "2026-12-31",
      checkin_time_ist: "13:20:00",
      checkin_method: "QR",
      team_member_names: "",
    },
  ];

  // First sync: converts Nived Row 2 in place, converts Solo Later Row 3 in place, appends CODEX as Row 4
  const env1 = await signAppsScriptEnvelope({ secret, records });
  assert.deepEqual(harness.post(env1), { ok: true, updated: 2, appended: 1 });
  assert.equal(harness.sheetData.length, 4); // header + 2 Nived rows + 1 Solo Later row

  // Verify Nived Row 2 (converted CODERUSH)
  assert.equal(harness.sheetData[1][2], regCoderush);
  assert.equal(harness.sheetData[1][3], "CODERUSH");
  assert.equal(harness.sheetData[1][5], "2026-12-31");
  assert.equal(harness.sheetData[1][6], "13:13:46");
  assert.equal(harness.sheetData[1][7], "Spot Registration");
  assert.equal(harness.sheetData[1][9], "Ansel");

  // Verify Solo Later Row 3 (blank-event row replaced cleanly, no obsolete blank row!)
  assert.equal(harness.sheetData[2][2], regLater);
  assert.equal(harness.sheetData[2][3], "INQUIZITIVE");
  assert.equal(harness.sheetData[2][9], "");

  // Verify Nived Row 4 (appended CODEX)
  assert.equal(harness.sheetData[3][2], regCodex);
  assert.equal(harness.sheetData[3][3], "CODEX");
  assert.equal(harness.sheetData[3][5], "2026-12-31");
  assert.equal(harness.sheetData[3][6], "13:13:46");
  assert.equal(harness.sheetData[3][7], "Spot Registration");
  assert.equal(harness.sheetData[3][9], "Abhiram");

  // Repeated sync: zero duplicates, updates all 3 rows in place
  const env2 = await signAppsScriptEnvelope({ secret, records });
  assert.deepEqual(harness.post(env2), { ok: true, updated: 3, appended: 0 });
  assert.equal(harness.sheetData.length, 4);
});

