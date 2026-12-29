/**
 * SRISHTI 2.7 — Pure Spot Registration Confirmation Email Helpers
 * Shared by Supabase Edge Functions and automated Node tests.
 */

export const SPOT_EMAIL_SUBJECT =
  "Welcome to SRISHTI 2.7 — Your Registration Pass";

export const SPOT_EMAIL_ALLOWED_STATUSES = [
  "pending",
  "sending",
  "sent",
  "failed",
  "skipped",
] as const;

export type SpotEmailStatus = (typeof SPOT_EMAIL_ALLOWED_STATUSES)[number];

export interface EmailLeaseRow {
  status: string;
  attempts: number;
  next_retry_at: string;
  lease_expires_at?: string | null;
}

/**
 * Mirrors the eligibility predicate inside `fn_claim_spot_registration_email`
 * and `fn_claim_due_spot_emails` for deterministic unit testing.
 */
export function isEmailClaimable(
  row: EmailLeaseRow,
  nowMs: number = Date.now(),
  maxAttempts: number = 10,
): boolean {
  if (row.attempts >= maxAttempts) return false;
  if (row.status === "sent" || row.status === "skipped") return false;
  if (row.status === "pending" || row.status === "failed") {
    const retryMs = new Date(row.next_retry_at).getTime();
    return Number.isFinite(retryMs) && retryMs <= nowMs;
  }
  if (row.status === "sending") {
    if (!row.lease_expires_at) return false;
    const leaseMs = new Date(row.lease_expires_at).getTime();
    return Number.isFinite(leaseMs) && leaseMs < nowMs;
  }
  return false;
}

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export function isValidEmail(email: string | null | undefined): boolean {
  if (typeof email !== "string") return false;
  const trimmed = email.trim();
  if (!trimmed || trimmed.length > 254) return false;
  return EMAIL_RE.test(trimmed);
}

export function escapeHtml(value: string | null | undefined): string {
  const s = String(value ?? "");
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/**
 * Returns the opaque QR payload compatible with existing SRISHTI 2.7 gate &
 * event check-in scanners. Never includes PII (email, phone, payment details).
 */
export function buildQrPayload(participantCode: string): string {
  const code = String(participantCode ?? "").trim();
  if (!code) {
    throw new Error("Participant code is required to build QR pass payload.");
  }
  return code;
}

export function computeEmailRetryDelayMs(attempts: number): number {
  const safeAttempts = Math.max(1, Math.min(attempts, 10));
  const baseMs = 60_000; // 1 minute
  const maxMs = 60 * 60_000; // 1 hour
  return Math.min(maxMs, baseMs * Math.pow(2, safeAttempts - 1));
}

export interface SpotWelcomeEmailParams {
  participantName: string;
  eventName: string;
  registrationId: string;
  participantCode: string;
  college?: string;
}

/**
 * Builds the HTML confirmation email referencing the inline MIME PNG QR
 * attachment via `cid:srishti_entry_pass` (supported by website/api/send_email.py).
 * Does NOT rely on `data:image` URIs.
 */
export function buildSpotWelcomeEmailHtml(
  params: SpotWelcomeEmailParams,
): string {
  const name = escapeHtml(params.participantName);
  const eventName = escapeHtml(params.eventName);
  const registrationId = escapeHtml(params.registrationId);
  const participantCode = escapeHtml(params.participantCode);
  const college = escapeHtml(params.college || "");

  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(SPOT_EMAIL_SUBJECT)}</title>
</head>
<body style="margin:0;padding:24px 0;background-color:#f4f7fb;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;color:#0f172a;">
  <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background-color:#f4f7fb;">
    <tr>
      <td align="center" style="padding:12px;">
        <table cellpadding="0" cellspacing="0" border="0" width="600" style="max-width:600px;width:100%;background-color:#ffffff;border-radius:16px;overflow:hidden;border:1px solid #e2e8f0;">
          <tr>
            <td style="background-color:#0f172a;padding:28px 32px;text-align:center;">
              <p style="margin:0 0 6px 0;color:#38bdf8;font-size:12px;font-weight:700;letter-spacing:2px;text-transform:uppercase;">Official Registration Pass</p>
              <h1 style="margin:0;color:#ffffff;font-size:24px;font-weight:800;">Welcome to SRISHTI 2.7!</h1>
            </td>
          </tr>
          <tr>
            <td style="padding:28px 32px;">
              <p style="margin:0 0 14px 0;font-size:15px;line-height:1.6;color:#1e293b;">
                Dear <strong>${name}</strong>,
              </p>
              <p style="margin:0 0 14px 0;font-size:15px;line-height:1.6;color:#1e293b;">
                Congratulations! You have successfully registered through our Spot Registration process.
              </p>
              <p style="margin:0 0 22px 0;font-size:15px;line-height:1.6;color:#1e293b;">
                We are delighted to welcome you to SRISHTI 2.7, hosted by St. Thomas College (Autonomous), Thrissur.
              </p>

              <table cellpadding="0" cellspacing="0" border="0" width="100%" style="background-color:#f8fafc;border:1px solid #e2e8f0;border-radius:12px;margin-bottom:24px;">
                <tr>
                  <td style="padding:18px 20px;">
                    <table cellpadding="0" cellspacing="0" border="0" width="100%">
                      <tr>
                        <td style="padding:4px 0;font-size:13px;color:#64748b;">Participant Name</td>
                        <td align="right" style="padding:4px 0;font-size:13px;font-weight:700;color:#0f172a;">${name}</td>
                      </tr>
                      <tr>
                        <td style="padding:4px 0;font-size:13px;color:#64748b;">Registered Event</td>
                        <td align="right" style="padding:4px 0;font-size:13px;font-weight:700;color:#0f172a;">${eventName}</td>
                      </tr>
                      <tr>
                        <td style="padding:4px 0;font-size:13px;color:#64748b;">Participant Code</td>
                        <td align="right" style="padding:4px 0;font-family:'Courier New',monospace;font-size:14px;font-weight:800;color:#0284c7;">${participantCode}</td>
                      </tr>
                      <tr>
                        <td style="padding:4px 0;font-size:13px;color:#64748b;">Registration ID</td>
                        <td align="right" style="padding:4px 0;font-family:'Courier New',monospace;font-size:12px;color:#334155;">${registrationId}</td>
                      </tr>${college ? `
                      <tr>
                        <td style="padding:4px 0;font-size:13px;color:#64748b;">College</td>
                        <td align="right" style="padding:4px 0;font-size:13px;color:#334155;">${college}</td>
                      </tr>` : ""}
                    </table>
                  </td>
                </tr>
              </table>

              <table cellpadding="0" cellspacing="0" border="0" width="100%" style="margin-bottom:22px;">
                <tr>
                  <td align="center" style="padding:18px;background-color:#ffffff;border:1px dashed #94a3b8;border-radius:12px;">
                    <img src="cid:srishti_entry_pass" width="220" height="220" alt="SRISHTI 2.7 QR Registration Pass" style="display:block;margin:0 auto 10px auto;border:0;" />
                    <div style="font-family:'Courier New',monospace;font-size:16px;font-weight:800;color:#0f172a;">${participantCode}</div>
                    <div style="font-size:12px;color:#64748b;margin-top:4px;">Your festival arrival has been recorded automatically.</div>
                  </td>
                </tr>
              </table>

              <p style="margin:0;font-size:13.5px;line-height:1.6;color:#475569;">
                Please present this QR pass at the appropriate event check-in point when your event begins.
                The QR pass image is also attached inline to this email for offline access.
              </p>
            </td>
          </tr>
          <tr>
            <td style="background-color:#f8fafc;padding:16px 32px;border-top:1px solid #e2e8f0;text-align:center;">
              <p style="margin:0;font-size:12px;color:#64748b;">
                SRISHTI 2.7 • St. Thomas College (Autonomous), Thrissur
              </p>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`;
}

