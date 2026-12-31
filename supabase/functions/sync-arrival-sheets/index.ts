import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import {
  ArrivalSheetsRecord,
  DEFAULT_WORKSHEET_NAME,
  computeSheetsBackoffMs,
  signAppsScriptEnvelope,
} from "../_shared/sheets_sync.ts";

const MAX_BATCH_SIZE = 50;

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
  const expected = Deno.env.get("SRISHTI_SHEETS_SYNC_SECRET") ?? "";
  if (!expected) return false;
  const auth = req.headers.get("Authorization") ?? "";
  const custom = req.headers.get("X-Sync-Secret") ?? "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7).trim() : custom.trim();
  return token.length > 0 && token === expected;
}

serve(async (req: Request) => {
  if (req.method !== "POST") return json({ success: false, error: "Method not allowed" }, 405);
  if (!isAuthorized(req)) return json({ success: false, error: "Unauthorized" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const key = getServiceKey();
  const appsScriptUrl = (Deno.env.get("GOOGLE_APPS_SCRIPT_URL") ?? "").trim();
  const appsScriptSecret = (Deno.env.get("GOOGLE_APPS_SCRIPT_SECRET") ?? "").trim();
  const worksheetName = (Deno.env.get("GOOGLE_SHEETS_WORKSHEET_NAME") ?? "").trim() || DEFAULT_WORKSHEET_NAME;

  if (!supabaseUrl || !key) {
    return json({ success: false, error: "Supabase server configuration missing" }, 503);
  }
  if (!appsScriptUrl || !appsScriptSecret) {
    return json({
      success: false,
      error: "Google Apps Script secrets (GOOGLE_APPS_SCRIPT_URL / GOOGLE_APPS_SCRIPT_SECRET) are not configured",
    }, 503);
  }

  const admin = createClient(supabaseUrl, key, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const workerId = `sheets-worker-${crypto.randomUUID()}`;
  const { data: dueJobs, error: jobsError } = await admin.rpc(
    "fn_claim_sheets_sync_batch",
    {
      p_limit: MAX_BATCH_SIZE,
      p_worker_id: workerId,
      p_lease_seconds: 180,
    },
  );

  if (jobsError) {
    console.error("Sheets queue claim failed:", jobsError.code);
    return json({ success: false, error: "Failed to claim sync queue batch" }, 500);
  }
  if (!dueJobs || dueJobs.length === 0) {
    return json({ success: true, processed: 0, updated: 0, appended: 0 });
  }

  const jobIds = dueJobs.map((j: { id: string }) => j.id);
  const arrivalIds = dueJobs.map((j: { arrival_checkin_id: string }) => j.arrival_checkin_id);

  try {
    const { data: rowsRaw, error: rowsError } = await admin.rpc(
      "fn_get_arrival_sheets_rows",
      { p_arrival_checkin_ids: arrivalIds },
    );
    if (rowsError) {
      throw new Error(`fn_get_arrival_sheets_rows failed: ${rowsError.code}`);
    }

    const records = (rowsRaw ?? []) as ArrivalSheetsRecord[];
    const envelope = await signAppsScriptEnvelope({
      secret: appsScriptSecret,
      records,
      worksheetName,
    });

    const appsScriptRes = await fetch(appsScriptUrl, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(envelope),
      redirect: "follow",
    });

    const rawText = await appsScriptRes.text().catch(() => "");
    let body: { ok?: boolean; updated?: number; appended?: number; error?: string } | null = null;
    try {
      body = rawText ? JSON.parse(rawText) : null;
    } catch {
      body = null;
    }

    // Apps Script ContentService returns HTTP 200 even on logical failures,
    // so ALWAYS require `body.ok === true`.
    if (!appsScriptRes.ok || !body || body.ok !== true) {
      const reason = body?.error
        ? String(body.error).slice(0, 180)
        : `HTTP ${appsScriptRes.status}`;
      throw new Error(`Apps Script sync failed: ${reason}`);
    }

    const syncedAt = new Date().toISOString();
    const { error: completeError } = await admin.rpc("fn_complete_sheets_sync_batch", {
      p_worker_id: workerId,
      p_job_ids: jobIds,
      p_claimed_seqs: dueJobs.map((j: { dirty_seq?: number }) => Number(j.dirty_seq ?? 1)),
    });
    if (completeError) {
      // Fallback: avoid leaving claimed leases stuck if completion RPC errors unexpectedly.
      console.error("fn_complete_sheets_sync_batch failed:", completeError.code);
      await admin
        .from("sheets_sync_queue")
        .update({
          status: "synced",
          synced_at: syncedAt,
          lease_expires_at: null,
          claimed_by: null,
          last_error: null,
          updated_at: syncedAt,
        })
        .in("id", jobIds)
        .eq("claimed_by", workerId);
    }

    return json({
      success: true,
      processed: dueJobs.length,
      updated: Number(body.updated ?? 0),
      appended: Number(body.appended ?? 0),
    });
  } catch (err) {
    const errorMsg = err instanceof Error ? err.message.slice(0, 240) : "Sheets sync failed";
    for (const job of dueJobs) {
      const nextAttempts = Number(job.attempts ?? 1);
      const nextRetryAt = new Date(Date.now() + computeSheetsBackoffMs(nextAttempts)).toISOString();
      await admin
        .from("sheets_sync_queue")
        .update({
          status: "failed",
          next_retry_at: nextRetryAt,
          lease_expires_at: null,
          claimed_by: null,
          last_error: errorMsg,
          updated_at: new Date().toISOString(),
        })
        .eq("id", job.id)
        .eq("claimed_by", workerId);
    }
    return json({ success: false, error: errorMsg }, 502);
  }
});
