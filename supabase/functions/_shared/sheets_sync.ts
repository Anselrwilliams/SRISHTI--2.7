/**
 * SRISHTI 2.7 — Pure Google Sheets Attendance Backup Helpers
 * Scope: Festival gate arrivals ONLY (public.arrival_checkins).
 * Never includes payment records or individual event attendance.
 */

export const DEFAULT_WORKSHEET_NAME = "Fest Check-ins";

export const SHEETS_HEADERS = [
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
] as const;

export interface ArrivalSheetsRecord {
  arrival_checkin_id: string;
  participant_name: string;
  participant_code: string;
  registration_ids: string;
  event_names: string;
  team_name?: string | null;
  team_member_names?: string | null;
  checked_in_at?: string;
  checkin_date_ist?: string;
  checkin_time_ist?: string;
  checkin_method?: string;
  source?: string;
}

/**
 * Extracts additional team member names from a `registrations.team_members`
 * JSONB array in original order.
 * - Does NOT exclude teammates who share the leader's name (since `team_members`
 *   already contains additional members only).
 * - Preserves legitimate teammates who share the same name within a registration.
 * - Safely ignores null, undefined, non-array, non-object, or blank entries.
 */
export function extractTeamMemberNames(
  rawTeamMembers: unknown,
): string {
  if (!Array.isArray(rawTeamMembers) || rawTeamMembers.length === 0) return "";
  const names: string[] = [];

  for (const entry of rawTeamMembers) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
    const rawName = (entry as Record<string, unknown>).name;
    if (typeof rawName !== "string") continue;
    const trimmed = rawName.trim();
    if (!trimmed) continue;
    names.push(trimmed);
  }

  return names.join(", ");
}

/**
 * Prevents spreadsheet formula injection (CWE-1236) by prefixing cells that
 * start with formula-triggering characters with a leading single quote.
 */
export function sanitizeSheetCell(value: unknown): string {
  const s = String(value ?? "");
  if (s.length === 0) return "";
  const first = s[0];
  if (
    first === "=" ||
    first === "+" ||
    first === "-" ||
    first === "@" ||
    first === "\t" ||
    first === "\r"
  ) {
    return `'${s}`;
  }
  return s;
}

/**
 * Formats an ISO-8601 timestamp into IST (Asia/Kolkata) date & time strings.
 */
export function formatIstDateTime(isoTimestamp: string): {
  date: string;
  time: string;
} {
  const d = new Date(isoTimestamp);
  if (Number.isNaN(d.getTime())) {
    throw new Error(`Invalid check-in timestamp: ${isoTimestamp}`);
  }
  const dateFmt = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Kolkata",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  });
  const timeFmt = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Asia/Kolkata",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  });
  return {
    date: dateFmt.format(d), // YYYY-MM-DD
    time: timeFmt.format(d), // HH:mm:ss
  };
}

export function formatCheckinMethod(source: string | null | undefined): string {
  const normalized = String(source ?? "").trim().toLowerCase();
  if (normalized === "qr") return "QR";
  if (normalized === "spot" || normalized === "spot_registration") {
    return "Spot Registration";
  }
  return String(source ?? "").trim() || "QR";
}

/**
 * Converts a database arrival record into the exact 10-column sheet row [A..J].
 * Column I (index 8) is the technical idempotency key (`arrival_checkin_id`).
 * Column J (index 9) is comma-separated additional team member names.
 * Missing team names and member names remain blank (`""`).
 */
export function buildSheetRow(record: ArrivalSheetsRecord): string[] {
  let dateIst = record.checkin_date_ist ?? "";
  let timeIst = record.checkin_time_ist ?? "";
  if ((!dateIst || !timeIst) && record.checked_in_at) {
    const formatted = formatIstDateTime(record.checked_in_at);
    dateIst = formatted.date;
    timeIst = formatted.time;
  }

  const method = record.checkin_method
    ? record.checkin_method
    : formatCheckinMethod(record.source);

  return [
    sanitizeSheetCell(record.participant_name),
    sanitizeSheetCell(record.participant_code),
    sanitizeSheetCell(record.registration_ids),
    sanitizeSheetCell(record.event_names),
    sanitizeSheetCell(record.team_name ?? ""),
    sanitizeSheetCell(dateIst),
    sanitizeSheetCell(timeIst),
    sanitizeSheetCell(method),
    String(record.arrival_checkin_id ?? "").trim(),
    sanitizeSheetCell(record.team_member_names ?? ""),
  ];
}

export interface UpsertPlan {
  updates: Array<{ rowNumber: number; values: string[] }>;
  appends: string[][];
}

/**
 * Builds the composite idempotency key for event-wise attendance rows:
 *   `${arrival_checkin_id}|${registration_id}` (lowercased, trimmed).
 * When a checked-in participant has no registered event yet, registration_id is "".
 */
export function makeSheetRowKey(
  arrivalCheckinId: string | null | undefined,
  registrationId: string | null | undefined,
): string {
  const arr = String(arrivalCheckinId ?? "").trim().toLowerCase();
  const reg = String(registrationId ?? "").trim().toLowerCase();
  return `${arr}|${reg}`;
}

/**
 * Plans idempotent event-wise updates vs appends using composite key
 * `(Column I: arrival_checkin_id, Column C: registration_id)`.
 * Legacy combined rows (matching arrival_checkin_id with blank or comma-separated
 * Column C) are converted in place by the first event row for that arrival.
 */
const SHEET_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function planUpsertOperations(
  existingColumnI: string[],
  rows: string[][],
  existingColumnC: string[] = [],
): UpsertPlan {
  const compositeToRow = new Map<string, number>();
  const legacyRowsByArrival = new Map<string, number[]>();

  for (let i = 0; i < existingColumnI.length; i++) {
    const arrKey = String(existingColumnI[i] ?? "").trim().toLowerCase();
    if (!arrKey) continue;
    const regCell = String(existingColumnC[i] ?? "").trim().toLowerCase();
    const rowNum = i + 2; // Row 1 is the header row
    if (!SHEET_UUID_RE.test(regCell)) {
      const list = legacyRowsByArrival.get(arrKey) ?? [];
      list.push(rowNum);
      legacyRowsByArrival.set(arrKey, list);
    } else {
      compositeToRow.set(`${arrKey}|${regCell}`, rowNum);
    }
  }

  const updates: Array<{ rowNumber: number; values: string[] }> = [];
  const appends: string[][] = [];
  const seenInBatch = new Set<string>();

  for (const row of rows) {
    const arrKey = String(row[8] ?? "").trim().toLowerCase();
    const regKey = String(row[2] ?? "").trim().toLowerCase();
    if (!arrKey) continue;
    const key = `${arrKey}|${regKey}`;
    if (seenInBatch.has(key)) continue;
    seenInBatch.add(key);

    const exactRowNumber = compositeToRow.get(key);
    if (exactRowNumber !== undefined) {
      updates.push({ rowNumber: exactRowNumber, values: row });
      continue;
    }

    const legacyList = legacyRowsByArrival.get(arrKey);
    if (legacyList && legacyList.length > 0 && regKey && !regKey.includes(",")) {
      const convertRowNum = legacyList.shift()!;
      updates.push({ rowNumber: convertRowNum, values: row });
      compositeToRow.set(key, convertRowNum);
      continue;
    }

    appends.push(row);
    compositeToRow.set(key, existingColumnI.length + 2 + appends.length - 1);
  }

  return { updates, appends };
}

/**
 * Exponential backoff for transient Google Sheets API / network failures.
 */
export function computeSheetsBackoffMs(attempts: number): number {
  const safeAttempts = Math.max(1, Math.min(attempts, 10));
  const baseMs = 30_000; // 30 seconds
  const maxMs = 60 * 60_000; // 1 hour
  return Math.min(maxMs, baseMs * Math.pow(2, safeAttempts - 1));
}

export interface SheetsLeaseJob {
  status: string;
  attempts: number;
  next_retry_at: string;
  lease_expires_at?: string | null;
}

/**
 * Mirrors the eligibility predicate inside `fn_claim_sheets_sync_batch` for
 * deterministic unit testing (stale processing recovery without resetting
 * active jobs).
 */
export function isSheetsJobClaimable(
  job: SheetsLeaseJob,
  nowMs: number = Date.now(),
  maxAttempts: number = 10,
): boolean {
  if (job.attempts >= maxAttempts) return false;
  if (job.status === "synced") return false;
  if (job.status === "pending" || job.status === "failed") {
    const retryMs = new Date(job.next_retry_at).getTime();
    return Number.isFinite(retryMs) && retryMs <= nowMs;
  }
  if (job.status === "processing") {
    if (!job.lease_expires_at) return false;
    const leaseMs = new Date(job.lease_expires_at).getTime();
    return Number.isFinite(leaseMs) && leaseMs < nowMs;
  }
  return false;
}

export interface AppsScriptEnvelope {
  timestamp: number;
  nonce: string;
  payload_json: string;
  signature: string;
}

/**
 * Canonical signing format shared byte-for-byte with
 * `supabase/apps-script/attendance_sync.gs`:
 *   canonical = `${timestamp}\n${nonce}\n${payload_json}`
 *   signature = lowercase hex HMAC-SHA256(secret, UTF-8(canonical))
 */
export function buildCanonicalSigningInput(
  timestamp: number,
  nonce: string,
  payloadJson: string,
): string {
  return `${Math.floor(timestamp)}\n${nonce}\n${payloadJson}`;
}

export async function computeHmacSha256Hex(
  secret: string,
  canonical: string,
): Promise<string> {
  const enc = new TextEncoder();
  const key = await globalThis.crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await globalThis.crypto.subtle.sign(
    "HMAC",
    key,
    enc.encode(canonical),
  );
  return Array.from(new Uint8Array(sig))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export function buildAppsScriptPayload(
  records: ArrivalSheetsRecord[],
  worksheetName: string = DEFAULT_WORKSHEET_NAME,
): {
  worksheet: string;
  headers: readonly string[];
  rows: Array<Record<string, unknown>>;
} {
  return {
    worksheet: worksheetName,
    headers: SHEETS_HEADERS,
    rows: records.map((rec) => {
      const values = buildSheetRow(rec);
      return {
        arrival_checkin_id: values[8],
        participant_name: values[0],
        participant_code: values[1],
        registration_ids: values[2],
        event_names: values[3],
        team_name: values[4],
        checkin_date_ist: values[5],
        checkin_time_ist: values[6],
        checkin_method: values[7],
        team_member_names: values[9],
        values,
      };
    }),
  };
}

export async function signAppsScriptEnvelope(params: {
  secret: string;
  records: ArrivalSheetsRecord[];
  worksheetName?: string;
  timestamp?: number;
  nonce?: string;
}): Promise<AppsScriptEnvelope> {
  const timestamp = Math.floor(params.timestamp ?? Date.now() / 1000);
  const nonce = (params.nonce ?? globalThis.crypto.randomUUID()).trim();
  const payload = buildAppsScriptPayload(
    params.records,
    params.worksheetName ?? DEFAULT_WORKSHEET_NAME,
  );
  const payloadJson = JSON.stringify(payload);
  const canonical = buildCanonicalSigningInput(timestamp, nonce, payloadJson);
  const signature = await computeHmacSha256Hex(params.secret, canonical);
  return {
    timestamp,
    nonce,
    payload_json: payloadJson,
    signature,
  };
}

