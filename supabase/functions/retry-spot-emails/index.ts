import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import QRCode from "npm:qrcode@1.5.4";
import {
  SPOT_EMAIL_SUBJECT,
  buildQrPayload,
  buildSpotWelcomeEmailHtml,
  computeEmailRetryDelayMs,
  isValidEmail,
} from "../_shared/spot_email.ts";

const MAILER_URL = "https://srishti2-7.vercel.app/api/send_email";
const MAX_BATCH_SIZE = 25;

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function getServiceKey(): string | null {
  const direct = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (direct) return direct;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}") as Record<string, string>;
    return Object.values(keys).find((value) => typeof value === "string") ?? null;
  } catch {
    return null;
  }
}

function isAuthorized(req: Request): boolean {
  const expected = Deno.env.get("SRISHTI_EMAIL_RETRY_SECRET") ?? "";
  if (!expected) return false;
  const auth = req.headers.get("Authorization") ?? "";
  const custom = req.headers.get("X-Retry-Secret") ?? "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7).trim() : custom.trim();
  return token.length > 0 && token === expected;
}

serve(async (req: Request) => {
  if (req.method !== "POST") return json({ success: false, error: "Method not allowed" }, 405);
  if (!isAuthorized(req)) return json({ success: false, error: "Unauthorized" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const key = getServiceKey();
  const mailerSecret = Deno.env.get("SRISHTI_MAILER_SECRET") ?? "";
  if (!supabaseUrl || !key || !mailerSecret) {
    return json({ success: false, error: "Email retry worker configuration missing" }, 503);
  }

  const admin = createClient(supabaseUrl, key, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const workerId = `retry-worker-${crypto.randomUUID()}`;
  const { data: dueRows, error } = await admin.rpc(
    "fn_claim_due_spot_emails",
    {
      p_limit: MAX_BATCH_SIZE,
      p_worker_id: workerId,
      p_lease_seconds: 120,
    },
  );

  if (error) {
    return json({ success: false, error: "Failed claiming due email rows" }, 500);
  }
  if (!dueRows || dueRows.length === 0) {
    return json({ success: true, processed: 0, sent: 0, failed: 0, skipped: 0 });
  }

  let sent = 0;
  let failed = 0;
  let skipped = 0;

  for (const row of dueRows) {
    const recipient = typeof row.recipient_email === "string" ? row.recipient_email.trim().toLowerCase() : "";
    if (!isValidEmail(recipient)) {
      await admin
        .from("spot_registration_emails")
        .update({
          status: "skipped",
          lease_expires_at: null,
          claimed_by: null,
          last_error: "No valid participant email address provided",
          updated_at: new Date().toISOString(),
        })
        .eq("id", row.id)
        .eq("claimed_by", workerId)
        .neq("status", "sent");
      skipped++;
      continue;
    }

    const nextAttempts = Number(row.attempts ?? 1);
    try {
      const { data: reg } = await admin
        .from("registrations")
        .select("id, participants(name, participant_code, college), events(name)")
        .eq("id", row.registration_id)
        .maybeSingle();

      const participant = (reg as Record<string, unknown> | null)?.participants as Record<string, unknown> | null;
      const event = (reg as Record<string, unknown> | null)?.events as Record<string, unknown> | null;
      const participantCode = String(participant?.participant_code ?? "");
      const participantName = String(participant?.name ?? "Participant");
      const college = String(participant?.college ?? "");
      const eventName = String(event?.name ?? "SRISHTI 2.7 Event");

      if (!participantCode) {
        throw new Error("Missing participant_code for QR pass");
      }

      const pngBytes = await QRCode.toBuffer(buildQrPayload(participantCode), {
        type: "png",
        width: 320,
        margin: 2,
        errorCorrectionLevel: "M",
      });
      const base64Png = btoa(String.fromCharCode(...pngBytes));
      const html = buildSpotWelcomeEmailHtml({
        participantName,
        eventName,
        registrationId: String(row.registration_id),
        participantCode,
        college,
      });

      const res = await fetch(MAILER_URL, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": `Bearer ${mailerSecret}`,
          "X-Mailer-Secret": mailerSecret,
        },
        body: JSON.stringify({
          to: recipient,
          subject: SPOT_EMAIL_SUBJECT,
          html,
          image: base64Png,
        }),
      });
      if (!res.ok) {
        throw new Error(`Mailer returned HTTP ${res.status}`);
      }

      await admin
        .from("spot_registration_emails")
        .update({
          status: "sent",
          sent_at: new Date().toISOString(),
          lease_expires_at: null,
          claimed_by: null,
          last_error: null,
          updated_at: new Date().toISOString(),
        })
        .eq("id", row.id)
        .eq("claimed_by", workerId);
      sent++;
    } catch (err) {
      const nextRetryAt = new Date(Date.now() + computeEmailRetryDelayMs(nextAttempts)).toISOString();
      await admin
        .from("spot_registration_emails")
        .update({
          status: "failed",
          next_retry_at: nextRetryAt,
          lease_expires_at: null,
          claimed_by: null,
          last_error: err instanceof Error ? err.message.slice(0, 240) : "Email retry failed",
          updated_at: new Date().toISOString(),
        })
        .eq("id", row.id)
        .eq("claimed_by", workerId)
        .neq("status", "sent");
      failed++;
    }
  }

  return json({ success: true, processed: dueRows.length, sent, failed, skipped });
});

