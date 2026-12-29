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
  registration_ids: "reg-1",
  event_names: "CODEX",
  team_name: null,
  checked_in_at: "2027-01-08T04:30:15Z",
  source: "spot",
};

const SAMPLE_RECORD_2 = {
  arrival_checkin_id: "550e8400-e29b-41d4-a716-446655440002",
  participant_name: "=EVIL()",
  participant_code: "SRI27-1002",
  registration_ids: "reg-2, reg-3",
  event_names: "CODERUSH, TRACEBOT",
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
});

