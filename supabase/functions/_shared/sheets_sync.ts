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
] as const;

export interface ArrivalSheetsRecord {
  arrival_checkin_id: string;
  participant_name: string;
  participant_code: string;
  registration_ids: string;
  event_names: string;
  team_name?: string | null;
  checked_in_at?: string;
  checkin_date_ist?: string;
  checkin_time_ist?: string;
  checkin_method?: string;
  source?: string;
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
 * Converts a database arrival record into the exact 9-column sheet row [A..I].
 * Column I (index 8) is the technical idempotency key (`arrival_checkin_id`).
 * Missing team names remain blank (`""`).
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
  ];
}

export interface UpsertPlan {
  updates: Array<{ rowNumber: number; values: string[] }>;
  appends: string[][];
}

/**
 * Plans idempotent updates vs appends using Column I (`arrival_checkin_id`).
 * `existingColumnI` should be the values of column I starting at row 2
 * (i.e., index 0 corresponds to spreadsheet row 2).
 */
export function planUpsertOperations(
  existingColumnI: string[],
  rows: string[][],
): UpsertPlan {
  const idToRow = new Map<string, number>();
  for (let i = 0; i < existingColumnI.length; i++) {
    const key = String(existingColumnI[i] ?? "").trim();
    if (key) {
      idToRow.set(key, i + 2); // Row 1 is the header row
    }
  }

  const updates: Array<{ rowNumber: number; values: string[] }> = [];
  const appends: string[][] = [];
  const seenInBatch = new Set<string>();

  for (const row of rows) {
    const key = String(row[8] ?? "").trim();
    if (!key || seenInBatch.has(key)) continue;
    seenInBatch.add(key);

    const existingRowNumber = idToRow.get(key);
    if (existingRowNumber !== undefined) {
      updates.push({ rowNumber: existingRowNumber, values: row });
    } else {
      appends.push(row);
      idToRow.set(key, existingColumnI.length + 2 + appends.length - 1);
    }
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

