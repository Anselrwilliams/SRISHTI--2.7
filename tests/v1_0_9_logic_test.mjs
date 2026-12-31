import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

import {
  SPOT_EMAIL_SUBJECT,
  SPOT_EMAIL_ALLOWED_STATUSES,
  buildQrPayload,
  buildSpotWelcomeEmailHtml,
  computeEmailRetryDelayMs,
  escapeHtml,
  isEmailClaimable,
  isValidEmail,
} from "../supabase/functions/_shared/spot_email.ts";

import {
  DEFAULT_WORKSHEET_NAME,
  SHEETS_HEADERS,
  buildSheetRow,
  computeSheetsBackoffMs,
  extractTeamMemberNames,
  formatCheckinMethod,
  formatIstDateTime,
  isSheetsJobClaimable,
  planUpsertOperations,
  sanitizeSheetCell,
} from "../supabase/functions/_shared/sheets_sync.ts";

const REPO_ROOT = path.resolve(import.meta.dirname, "..");

const MIGRATION_SQL = fs.readFileSync(
  path.join(
    REPO_ROOT,
    "supabase/migrations/20261229213000_v1_0_9_auto_checkin_email_sheets.sql",
  ),
  "utf8",
);

const SPOT_REGISTER_TS = fs.readFileSync(
  path.join(REPO_ROOT, "supabase/functions/spot-register/index.ts"),
  "utf8",
);

const RETRY_EMAILS_TS = fs.readFileSync(
  path.join(REPO_ROOT, "supabase/functions/retry-spot-emails/index.ts"),
  "utf8",
);

const SYNC_SHEETS_TS = fs.readFileSync(
  path.join(REPO_ROOT, "supabase/functions/sync-arrival-sheets/index.ts"),
  "utf8",
);

test("1. Email subject, required wording, details, CID QR pass, and no data:image", () => {
  assert.equal(
    SPOT_EMAIL_SUBJECT,
    "Welcome to SRISHTI 2.7 — Your Registration Pass",
  );
  assert.deepEqual([...SPOT_EMAIL_ALLOWED_STATUSES], [
    "pending",
    "sending",
    "sent",
    "failed",
    "skipped",
  ]);

  const html = buildSpotWelcomeEmailHtml({
    participantName: "Asha Nair",
    eventName: "Tracebot",
    registrationId: "reg-uuid-123",
    participantCode: "SRI27-1042",
    college: "St. Thomas College",
  });

  assert.match(html, /Welcome to SRISHTI 2\.7!/);
  assert.match(
    html,
    /Congratulations! You have successfully registered through our Spot Registration process\./,
  );
  assert.match(
    html,
    /We are delighted to welcome you to SRISHTI 2\.7, hosted by St\. Thomas College \(Autonomous\), Thrissur\./,
  );
  assert.match(html, /Asha Nair/);
  assert.match(html, /Tracebot/);
  assert.match(html, /reg-uuid-123/);
  assert.match(html, /SRI27-1042/);
  assert.match(html, /src="cid:srishti_entry_pass"/);
  assert.doesNotMatch(html, /data:image/i);
});

test("2. Email HTML escaping, validation, QR payload safety, and retry backoff", () => {
  assert.equal(
    escapeHtml(`<script>alert("x")</script>'&`),
    "&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&#39;&amp;",
  );
  const html = buildSpotWelcomeEmailHtml({
    participantName: `<img src=x onerror=alert(1)>`,
    eventName: `Codex & More`,
    registrationId: `id-"1"`,
    participantCode: "SRI27-2000",
  });
  assert.doesNotMatch(html, /<img src=x/);
  assert.match(html, /&lt;img src=x onerror=alert\(1\)&gt;/);
  assert.match(html, /Codex &amp; More/);

  assert.equal(isValidEmail("student@example.com"), true);
  assert.equal(isValidEmail("not-an-email"), false);
  assert.equal(isValidEmail(""), false);
  assert.equal(isValidEmail(null), false);

  assert.equal(buildQrPayload(" SRI27-2000 "), "SRI27-2000");
  assert.throws(() => buildQrPayload("   "));

  assert.equal(computeEmailRetryDelayMs(1), 60_000);
  assert.equal(computeEmailRetryDelayMs(2), 120_000);
  assert.ok(computeEmailRetryDelayMs(10) <= 60 * 60_000);
});

test("3. Google Sheets headers, worksheet name, IST conversion, and check-in methods", () => {
  assert.equal(DEFAULT_WORKSHEET_NAME, "Fest Check-ins");
  assert.deepEqual([...SHEETS_HEADERS], [
    "Participant Name",
    "Participant ID",
    "Registration ID",
    "Event Name",
    "Team Name",
    "Check-in Date (IST)",
    "Check-in Time (IST)",
    "Check-in Method",
    "Arrival Check-in UUID",
    "Team Member Names",
  ]);

  // 2027-01-08T04:30:15Z == 2027-01-08 10:00:15 IST (+05:30)
  const ist = formatIstDateTime("2027-01-08T04:30:15Z");
  assert.equal(ist.date, "2027-01-08");
  assert.equal(ist.time, "10:00:15");

  // Midnight rollover check: 2027-01-07T20:00:00Z == 2027-01-08 01:30:00 IST
  const rollover = formatIstDateTime("2027-01-07T20:00:00Z");
  assert.equal(rollover.date, "2027-01-08");
  assert.equal(rollover.time, "01:30:00");

  assert.equal(formatCheckinMethod("qr"), "QR");
  assert.equal(formatCheckinMethod("spot"), "Spot Registration");
  assert.equal(formatCheckinMethod("spot_registration"), "Spot Registration");
});

test("4. Google Sheets row builder aggregates, keeps team name blank, and prevents formula injection", () => {
  assert.equal(sanitizeSheetCell("=SUM(A1:A2)"), "'=SUM(A1:A2)");
  assert.equal(sanitizeSheetCell("+1234"), "'+1234");
  assert.equal(sanitizeSheetCell("-cmd"), "'-cmd");
  assert.equal(sanitizeSheetCell("@malicious"), "'@malicious");
  assert.equal(sanitizeSheetCell("\ttab"), "'\ttab");
  assert.equal(sanitizeSheetCell("\rcr"), "'\rcr");
  assert.equal(sanitizeSheetCell("Normal Name"), "Normal Name");

  const row = buildSheetRow({
    arrival_checkin_id: "arr-uuid-001",
    participant_name: "=HYPERLINK(\"http://evil\")",
    participant_code: "SRI27-1001",
    registration_ids: "reg-1, reg-2",
    event_names: "Codex, Tracebot",
    team_name: null,
    checked_in_at: "2027-01-08T04:30:15Z",
    source: "spot",
  });

  assert.equal(row.length, 10);
  assert.equal(row[0], "'=HYPERLINK(\"http://evil\")");
  assert.equal(row[1], "SRI27-1001");
  assert.equal(row[2], "reg-1, reg-2");
  assert.equal(row[3], "Codex, Tracebot");
  assert.equal(row[4], ""); // Missing team name remains blank
  assert.equal(row[5], "2027-01-08");
  assert.equal(row[6], "10:00:15");
  assert.equal(row[7], "Spot Registration");
  assert.equal(row[8], "arr-uuid-001");
  assert.equal(row[9], ""); // Missing team member names remain blank
});

test("5. Google Sheets upsert planner prevents duplicates on retry and deduplicates batches", () => {
  const rowExisting = buildSheetRow({
    arrival_checkin_id: "uuid-existing",
    participant_name: "Updated Name",
    participant_code: "SRI27-1001",
    registration_ids: "reg-1",
    event_names: "Codex",
    checked_in_at: "2027-01-08T04:30:00Z",
    source: "qr",
  });
  const rowNew = buildSheetRow({
    arrival_checkin_id: "uuid-new",
    participant_name: "New Arrival",
    participant_code: "SRI27-1002",
    registration_ids: "reg-3",
    event_names: "Inquizitive",
    checked_in_at: "2027-01-08T05:00:00Z",
    source: "spot",
  });

  const plan = planUpsertOperations(
    ["uuid-other", "uuid-existing"],
    [rowExisting, rowNew, rowNew],
    ["reg-other", "reg-1"],
  );

  assert.equal(plan.updates.length, 1);
  assert.equal(plan.updates[0].rowNumber, 3); // index 1 -> row 3
  assert.equal(plan.updates[0].values[8], "uuid-existing");
  assert.equal(plan.appends.length, 1);
  assert.equal(plan.appends[0][8], "uuid-new");

  assert.equal(computeSheetsBackoffMs(1), 30_000);
  assert.equal(computeSheetsBackoffMs(2), 60_000);
  assert.ok(computeSheetsBackoffMs(10) <= 60 * 60_000);
});

test("6. Migration SQL enforces atomic auto check-in, no event_attendance side effect, RLS, and arrival-only Sheets sync", () => {
  // Auto check-in inside fn_create_spot_registration after payment & registration checks
  const paymentCheckIdx = MIGRATION_SQL.indexOf("PAYMENT_MISMATCH");
  const regInsertIdx = MIGRATION_SQL.indexOf("INSERT INTO public.registrations");
  const arrivalInsertIdx = MIGRATION_SQL.indexOf("INSERT INTO public.arrival_checkins");
  assert.ok(paymentCheckIdx > 0 && regInsertIdx > paymentCheckIdx);
  assert.ok(arrivalInsertIdx > regInsertIdx);

  // Source is 'spot', attributed to coordinator, idempotent via ON CONFLICT
  assert.match(MIGRATION_SQL, /'spot'/);
  assert.match(MIGRATION_SQL, /v_coordinator\.id/);
  assert.match(MIGRATION_SQL, /ON CONFLICT \(participant_id\) DO NOTHING/);

  // Never inserts into event_attendance
  assert.doesNotMatch(MIGRATION_SQL, /INSERT\s+INTO\s+public\.event_attendance/i);

  // Durable queues have RLS enabled and revoke anon/authenticated
  assert.match(
    MIGRATION_SQL,
    /ALTER TABLE public\.spot_registration_emails ENABLE ROW LEVEL SECURITY/,
  );
  assert.match(
    MIGRATION_SQL,
    /REVOKE ALL ON TABLE public\.spot_registration_emails FROM PUBLIC, anon, authenticated/,
  );
  assert.match(
    MIGRATION_SQL,
    /ALTER TABLE public\.sheets_sync_queue ENABLE ROW LEVEL SECURITY/,
  );
  assert.match(
    MIGRATION_SQL,
    /REVOKE ALL ON TABLE public\.sheets_sync_queue FROM PUBLIC, anon, authenticated/,
  );

  // Trigger is strictly on public.arrival_checkins
  assert.match(
    MIGRATION_SQL,
    /CREATE TRIGGER trg_enqueue_arrival_sheets_sync\s+AFTER INSERT ON public\.arrival_checkins/,
  );

  // Sheets helper RPC excludes payment columns
  const rpcStart = MIGRATION_SQL.indexOf("CREATE OR REPLACE FUNCTION public.fn_get_arrival_sheets_rows");
  const rpcEnd = MIGRATION_SQL.indexOf("REVOKE ALL ON FUNCTION public.fn_get_arrival_sheets_rows");
  const rpcBody = MIGRATION_SQL.slice(rpcStart, rpcEnd);
  assert.doesNotMatch(rpcBody, /payment_amount|payment_reference|payment_status|payment_method/i);

  // Edge Functions require server-side auth secrets & never log credentials
  assert.match(RETRY_EMAILS_TS, /SRISHTI_EMAIL_RETRY_SECRET/);
  assert.match(SYNC_SHEETS_TS, /SRISHTI_SHEETS_SYNC_SECRET/);
  assert.match(SYNC_SHEETS_TS, /GOOGLE_APPS_SCRIPT_URL/);
  assert.match(SYNC_SHEETS_TS, /GOOGLE_APPS_SCRIPT_SECRET/);
  assert.match(SPOT_REGISTER_TS, /dispatchSpotConfirmationEmail/);
  assert.doesNotMatch(SPOT_REGISTER_TS, /console\.log\(.*(secret|token|password|key)/i);
  assert.doesNotMatch(SYNC_SHEETS_TS, /console\.log\(.*(private_key|access_token|secret)/i);
});

test("7. No Google service-account credentials or Sheets secrets exist in Flutter app", () => {
  const flutterLib = path.join(REPO_ROOT, "flutter-app/lib");
  const stack = [flutterLib];
  while (stack.length > 0) {
    const dir = stack.pop();
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else if (entry.name.endsWith(".dart")) {
        const content = fs.readFileSync(full, "utf8");
        assert.doesNotMatch(
          content,
          /GOOGLE_SERVICE_ACCOUNT|sheets\.googleapis\.com|BEGIN PRIVATE KEY|SRISHTI_MAILER_SECRET|SRISHTI_SHEETS_SYNC_SECRET/,
          `Forbidden secret reference found in ${full}`,
        );
      }
    }
  }
});

test("8. Atomic email claim semantics prevent concurrent sends and recover expired leases", () => {
  const now = Date.parse("2027-01-08T05:00:00Z");

  // Pending due row is claimable by exactly one worker
  const pendingRow = {
    status: "pending",
    attempts: 0,
    next_retry_at: "2027-01-08T04:59:59Z",
    lease_expires_at: null,
  };
  assert.equal(isEmailClaimable(pendingRow, now), true);

  // Simulate worker 1 claiming it -> worker 2 cannot claim while lease is active
  const activeClaim = {
    status: "sending",
    attempts: 1,
    next_retry_at: "2027-01-08T04:59:59Z",
    lease_expires_at: "2027-01-08T05:02:00Z",
  };
  assert.equal(isEmailClaimable(activeClaim, now), false);

  // Once the lease expires, recovery worker can reclaim
  const expiredClaim = {
    status: "sending",
    attempts: 1,
    next_retry_at: "2027-01-08T04:59:59Z",
    lease_expires_at: "2027-01-08T04:59:00Z",
  };
  assert.equal(isEmailClaimable(expiredClaim, now), true);

  // Sent/skipped/max-attempts rows are never claimable
  assert.equal(isEmailClaimable({ status: "sent", attempts: 1, next_retry_at: "2027-01-08T04:00:00Z" }, now), false);
  assert.equal(isEmailClaimable({ status: "skipped", attempts: 0, next_retry_at: "2027-01-08T04:00:00Z" }, now), false);
  assert.equal(isEmailClaimable({ status: "failed", attempts: 10, next_retry_at: "2027-01-08T04:00:00Z" }, now), false);

  // SQL & Edge Functions use atomic RPC with FOR UPDATE SKIP LOCKED and claimed_by fencing
  assert.match(MIGRATION_SQL, /FUNCTION public\.fn_claim_spot_registration_email/);
  assert.match(MIGRATION_SQL, /FUNCTION public\.fn_claim_due_spot_emails/);
  assert.match(MIGRATION_SQL, /FOR UPDATE SKIP LOCKED/);
  assert.match(SPOT_REGISTER_TS, /fn_claim_spot_registration_email/);
  assert.match(RETRY_EMAILS_TS, /fn_claim_due_spot_emails/);
  assert.match(SPOT_REGISTER_TS, /\.eq\("claimed_by", workerId\)/);
  assert.match(RETRY_EMAILS_TS, /\.eq\("claimed_by", workerId\)/);
});

test("9. Atomic Sheets batch claim prevents duplicates, protects active jobs, and recovers stale leases", () => {
  const now = Date.parse("2027-01-08T06:00:00Z");

  // Pending job is claimable
  assert.equal(isSheetsJobClaimable({
    status: "pending",
    attempts: 0,
    next_retry_at: "2027-01-08T05:59:00Z",
  }, now), true);

  // Active processing job MUST NOT be reset
  assert.equal(isSheetsJobClaimable({
    status: "processing",
    attempts: 1,
    next_retry_at: "2027-01-08T05:59:00Z",
    lease_expires_at: "2027-01-08T06:03:00Z",
  }, now), false);

  // Expired processing lease IS recoverable
  assert.equal(isSheetsJobClaimable({
    status: "processing",
    attempts: 1,
    next_retry_at: "2027-01-08T05:59:00Z",
    lease_expires_at: "2027-01-08T05:59:59Z",
  }, now), true);

  // Failed job waits for backoff, then becomes retryable
  assert.equal(isSheetsJobClaimable({
    status: "failed",
    attempts: 2,
    next_retry_at: "2027-01-08T06:01:00Z",
  }, now), false);
  assert.equal(isSheetsJobClaimable({
    status: "failed",
    attempts: 2,
    next_retry_at: "2027-01-08T06:00:00Z",
  }, now), true);

  // Max attempts & synced rows are never claimed
  assert.equal(isSheetsJobClaimable({
    status: "failed",
    attempts: 10,
    next_retry_at: "2027-01-08T05:00:00Z",
  }, now), false);
  assert.equal(isSheetsJobClaimable({
    status: "synced",
    attempts: 1,
    next_retry_at: "2027-01-08T05:00:00Z",
  }, now), false);

  assert.match(MIGRATION_SQL, /FUNCTION public\.fn_claim_sheets_sync_batch/);
  assert.match(MIGRATION_SQL, /REVOKE ALL ON FUNCTION public\.fn_claim_sheets_sync_batch/);
  assert.match(SYNC_SHEETS_TS, /fn_claim_sheets_sync_batch/);
  assert.match(SYNC_SHEETS_TS, /\.eq\("claimed_by", workerId\)/);
});

test("10. Mailer endpoint and participant-profile fail closed when SRISHTI_MAILER_SECRET is missing", () => {
  const mailerPy = fs.readFileSync(
    path.join(REPO_ROOT, "website/api/send_email.py"),
    "utf8",
  );
  assert.match(mailerPy, /hmac\.compare_digest/);
  assert.match(mailerPy, /if not secret:\s+self\.send_response\(503\)/);
  assert.match(mailerPy, /self\.send_response\(401\)/);
  assert.doesNotMatch(mailerPy, /if secret:\s+auth_header/);

  const participantProfileTs = fs.readFileSync(
    path.join(REPO_ROOT, "supabase/functions/participant-profile/index.ts"),
    "utf8",
  );
  assert.match(participantProfileTs, /if \(!secret\)[\s\S]*?status:\s*503/);
  assert.doesNotMatch(participantProfileTs, /if \(secret\)\s*\{\s*headers\[/);
});

test("11. Team Member Names extraction preserves same-name members and handles malformed JSONB", () => {
  // Individual registration
  assert.equal(extractTeamMemberNames([]), "");
  assert.equal(extractTeamMemberNames(null), "");
  assert.equal(extractTeamMemberNames(undefined), "");

  // Two-member team (website shape)
  assert.equal(
    extractTeamMemberNames(
      [{ name: "Rahul", email: "rahul@example.com", phone: "9000000001", roll: "CS01" }],
    ),
    "Rahul",
  );

  // Five-member team (spot shape with college)
  assert.equal(
    extractTeamMemberNames(
      [
        { name: "Amal", phone: "9000000001", college: "STC" },
        { name: "Joel", phone: "9000000002", college: "GEC" },
        { name: "Alan", phone: "9000000003", college: "STC" },
        { name: "Nived", phone: "9000000004", college: "VIT" },
      ],
    ),
    "Amal, Joel, Alan, Nived",
  );

  // Preserves teammate who shares leader's name AND teammates who share the same name
  assert.equal(
    extractTeamMemberNames([{ name: "Arun" }, { name: "Rahul" }, { name: "Rahul" }]),
    "Arun, Rahul, Rahul",
  );

  // Malformed entries ignored safely
  assert.equal(extractTeamMemberNames("not-an-array"), "");
  assert.equal(extractTeamMemberNames({ name: "Rahul" }), "");
  assert.equal(
    extractTeamMemberNames(
      [null, 42, "str", [], {}, { name: "   " }, { name: 123 }, { name: "  Meera  " }],
    ),
    "Meera",
  );

  // Formula injection protection on Column J
  const row = buildSheetRow({
    arrival_checkin_id: "arr-uuid-009",
    participant_name: "Arun",
    participant_code: "SRI27-1009",
    registration_ids: "reg-9",
    event_names: "CODEX",
    team_member_names: "=IMPORTXML(\"http://evil\",\"//a\")",
    checked_in_at: "2027-01-08T04:30:15Z",
    source: "qr",
  });
  assert.equal(row[9], "'=IMPORTXML(\"http://evil\",\"//a\")");

  // Additive migration preserves same-name members and enforces service_role-only access
  const teamMembersMigration = fs.readFileSync(
    path.join(
      REPO_ROOT,
      "supabase/migrations/20261231133000_add_team_member_names_to_sheets_sync.sql",
    ),
    "utf8",
  );
  assert.match(teamMembersMigration, /team_member_names TEXT/);
  assert.match(teamMembersMigration, /jsonb_typeof\(r\.team_members\) = 'array'/);
  assert.match(teamMembersMigration, /jsonb_typeof\(elem\.val\) = 'object'/);
  // Must NOT exclude teammates who share the leader's name
  assert.doesNotMatch(teamMembersMigration, /LOWER\(TRIM\(COALESCE\(p\.name, ''\)\)\)/);
  assert.match(teamMembersMigration, /REVOKE ALL ON FUNCTION public\.fn_get_arrival_sheets_rows\(UUID\[\]\) FROM PUBLIC, anon, authenticated/);
  assert.match(teamMembersMigration, /GRANT EXECUTE ON FUNCTION public\.fn_get_arrival_sheets_rows\(UUID\[\]\) TO service_role/);
  assert.doesNotMatch(teamMembersMigration, /payment_amount|payment_reference|payment_status|payment_method/i);
});

