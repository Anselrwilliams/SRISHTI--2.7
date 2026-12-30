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
import {
  sanitizeTeamMembers,
  validatePaymentUpiId,
} from "../_shared/spot_registration.ts";

const MAILER_URL = "https://srishti2-7.vercel.app/api/send_email";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-api-version",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function serviceKey(): string | null {
  const direct = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (direct) return direct;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}") as Record<string, string>;
    return Object.values(keys).find((value) => typeof value === "string") ?? null;
  } catch {
    return null;
  }
}

async function dispatchSpotConfirmationEmail(params: {
  admin: ReturnType<typeof createClient>;
  registrationId: string;
  participantName: string;
  participantCode: string;
  eventName: string;
  college: string;
  recipientEmail: string | null;
}): Promise<"sent" | "failed" | "skipped"> {
  const {
    admin,
    registrationId,
    participantName,
    participantCode,
    eventName,
    college,
    recipientEmail,
  } = params;

  if (!isValidEmail(recipientEmail)) {
    await admin
      .from("spot_registration_emails")
      .update({
        status: "skipped",
        last_error: "No valid participant email address provided",
        updated_at: new Date().toISOString(),
      })
      .eq("registration_id", registrationId)
      .neq("status", "sent");
    return "skipped";
  }

  // Atomic lease claim prevents concurrent spot-register + retry-worker duplicates.
  const workerId = `spot-register-${crypto.randomUUID()}`;
  const { data: claimedRows, error: claimError } = await admin.rpc(
    "fn_claim_spot_registration_email",
    {
      p_registration_id: registrationId,
      p_worker_id: workerId,
      p_lease_seconds: 120,
    },
  );

  if (claimError) {
    console.error("Email claim RPC failed:", claimError.code ?? "error");
    return "failed";
  }

  const emailRow = Array.isArray(claimedRows) && claimedRows.length > 0
    ? claimedRows[0] as { id: string; attempts: number }
    : null;

  if (!emailRow) {
    // Already 'sent', 'skipped', actively 'sending', or waiting for backoff retry.
    const { data: current } = await admin
      .from("spot_registration_emails")
      .select("status")
      .eq("registration_id", registrationId)
      .maybeSingle();
    if (current?.status === "sent") return "sent";
    if (current?.status === "skipped") return "skipped";
    return "failed";
  }

  const nextAttempts = Number(emailRow.attempts ?? 1);
  const mailerSecret = Deno.env.get("SRISHTI_MAILER_SECRET") ?? "";
  if (!mailerSecret) {
    const nextRetryAt = new Date(Date.now() + computeEmailRetryDelayMs(nextAttempts)).toISOString();
    await admin
      .from("spot_registration_emails")
      .update({
        status: "failed",
        next_retry_at: nextRetryAt,
        lease_expires_at: null,
        claimed_by: null,
        last_error: "SRISHTI_MAILER_SECRET is not configured",
        updated_at: new Date().toISOString(),
      })
      .eq("id", emailRow.id)
      .eq("claimed_by", workerId)
      .neq("status", "sent");
    return "failed";
  }

  try {
    const qrPayload = buildQrPayload(participantCode);
    const pngBytes = await QRCode.toBuffer(qrPayload, {
      type: "png",
      width: 320,
      margin: 2,
      errorCorrectionLevel: "M",
    });
    const base64Png = btoa(String.fromCharCode(...pngBytes));

    const html = buildSpotWelcomeEmailHtml({
      participantName,
      eventName,
      registrationId,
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
        to: recipientEmail!.trim().toLowerCase(),
        subject: SPOT_EMAIL_SUBJECT,
        html,
        image: base64Png,
      }),
    });

    if (!res.ok) {
      const nextRetryAt = new Date(Date.now() + computeEmailRetryDelayMs(nextAttempts)).toISOString();
      await admin
        .from("spot_registration_emails")
        .update({
          status: "failed",
          next_retry_at: nextRetryAt,
          lease_expires_at: null,
          claimed_by: null,
          last_error: `Mailer returned HTTP ${res.status}`,
          updated_at: new Date().toISOString(),
        })
        .eq("id", emailRow.id)
        .eq("claimed_by", workerId)
        .neq("status", "sent");
      return "failed";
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
      .eq("id", emailRow.id)
      .eq("claimed_by", workerId);
    return "sent";
  } catch (err) {
    const nextRetryAt = new Date(Date.now() + computeEmailRetryDelayMs(nextAttempts)).toISOString();
    await admin
      .from("spot_registration_emails")
      .update({
        status: "failed",
        next_retry_at: nextRetryAt,
        lease_expires_at: null,
        claimed_by: null,
        last_error: err instanceof Error ? err.message.slice(0, 240) : "Email dispatch failed",
        updated_at: new Date().toISOString(),
      })
      .eq("id", emailRow.id)
      .eq("claimed_by", workerId)
      .neq("status", "sent");
    return "failed";
  }
}

serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ success: false, error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const key = serviceKey();
  if (!supabaseUrl || !key) {
    console.error("Spot registration is missing Supabase server configuration.");
    return json({ success: false, error: "Registration service unavailable" }, 503);
  }

  const authorization = req.headers.get("Authorization") ?? "";
  const tokenMatch = authorization.match(/^Bearer\s+(.+)$/i);
  if (!tokenMatch) return json({ success: false, error: "Authentication required" }, 401);

  const admin = createClient(supabaseUrl, key, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await admin.auth.getUser(tokenMatch[1]);
  const user = userData.user;
  if (userError || !user) return json({ success: false, error: "Authentication required" }, 401);

  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (raw.length > 64_000) return json({ success: false, error: "Request is too large" }, 413);
    body = JSON.parse(raw);
  } catch {
    return json({ success: false, error: "Invalid request body" }, 400);
  }

  const participant = body.participant;
  const payment = body.payment;
  const teamMembers = body.team_members;
  const eventId = typeof body.event_id === "string" ? body.event_id : "";
  if (!eventId || !participant || typeof participant !== "object" || Array.isArray(participant)) {
    return json({ success: false, error: "Event and participant details are required" }, 400);
  }
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    return json({ success: false, error: "Payment details are required" }, 400);
  }

  const person = participant as Record<string, unknown>;
  const pay = payment as Record<string, unknown>;
  const requiredText = ["name", "phone", "college"] as const;
  for (const field of requiredText) {
    if (typeof person[field] !== "string" || !person[field].trim()) {
      return json({ success: false, error: `${field} is required` }, 400);
    }
  }
  const sanitizedMembers = sanitizeTeamMembers(teamMembers);
  if (!sanitizedMembers.ok) {
    return json({ success: false, error: sanitizedMembers.error }, 400);
  }
  if (pay.verified !== true || typeof pay.amount !== "number" || !Number.isFinite(pay.amount)) {
    return json({ success: false, error: "Payment must be verified and include a valid amount" }, 400);
  }
  const paymentMethod = typeof pay.method === "string" ? pay.method.trim().toLowerCase() : "upi";
  const validatedUpi = validatePaymentUpiId(paymentMethod, pay.upi_id);
  if (!validatedUpi.ok) {
    return json({ success: false, error: validatedUpi.error }, 400);
  }

  // The database procedure rechecks active role, event state, min/max team size,
  // member colleges, official fee, approved UPI destination, duplicates, and payment fields.
  const { data, error } = await admin.rpc("fn_create_spot_registration", {
    p_coordinator_auth_id: user.id,
    p_event_id: eventId,
    p_participant_name: (person.name as string).trim(),
    p_participant_phone: (person.phone as string).trim(),
    p_participant_email: typeof person.email === "string" ? person.email.trim() : "",
    p_participant_college: (person.college as string).trim(),
    p_participant_department: typeof person.department === "string" ? person.department.trim() : "General",
    p_participant_year: typeof person.year === "string" ? person.year.trim() : "1st Year",
    p_team_members: sanitizedMembers.value,
    p_payment_method: paymentMethod,
    p_payment_amount: pay.amount,
    p_payment_reference: typeof pay.reference === "string" ? pay.reference : null,
    p_payment_upi_id: validatedUpi.value,
  });

  if (error) {
    const message = error.message ?? "Registration could not be completed";
    if (message.includes("DUPLICATE_REGISTRATION") || error.code === "23505") {
      return json({ success: false, is_duplicate: true, error: "DUPLICATE_REGISTRATION" }, 409);
    }
    if (message.includes("UNAUTHORIZED") || message.includes("FORBIDDEN")) {
      return json({ success: false, error: "Only active registration coordinators and admins can register on the spot" }, 403);
    }
    if (message.includes("EVENT_NOT_FOUND")) return json({ success: false, error: "Event not found" }, 404);
    if (message.includes("PAYMENT_MISMATCH")) return json({ success: false, error: "Payment amount does not match the event fee" }, 400);
    if (/^(22|P0002)/.test(error.code ?? "")) return json({ success: false, error: message.split(":").slice(1).join(":").trim() || "Invalid registration details" }, 400);
    console.error("Spot registration RPC failed:", error.code, message);
    return json({ success: false, error: "Registration could not be completed" }, 500);
  }

  // Non-blocking, idempotent confirmation email dispatch with inline CID QR pass.
  // Any email failure NEVER rolls back registration or automatic gate arrival.
  let emailStatus: "sent" | "failed" | "skipped" = "skipped";
  const resultObj = data && typeof data === "object" ? data as Record<string, unknown> : null;
  const resultData = resultObj?.data && typeof resultObj.data === "object"
    ? resultObj.data as Record<string, unknown>
    : null;

  if (resultObj?.success === true && resultData) {
    const registrationId = typeof resultData.registration_id === "string"
      ? resultData.registration_id
      : "";
    const participantCode = typeof resultData.participant_code === "string"
      ? resultData.participant_code
      : "";
    const eventName = typeof resultData.event_name === "string"
      ? resultData.event_name
      : "SRISHTI 2.7 Event";
    const recipientEmail = typeof resultData.recipient_email === "string"
      ? resultData.recipient_email
      : (typeof person.email === "string" ? person.email.trim().toLowerCase() : null);

    if (registrationId && participantCode) {
      emailStatus = await dispatchSpotConfirmationEmail({
        admin,
        registrationId,
        participantName: (person.name as string).trim(),
        participantCode,
        eventName,
        college: (person.college as string).trim(),
        recipientEmail,
      });
    }
    resultData.email_status = emailStatus;
  }

  return json(data);
});
