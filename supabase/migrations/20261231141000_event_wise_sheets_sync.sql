-- ==============================================================================
-- SRISHTI 2.7 — Forward Migration: Event-Wise Google Sheets Attendance Sync
-- Scope: Festival gate arrivals ONLY (`public.arrival_checkins`).
--
-- Fixes:
--   1. Returns ONE spreadsheet row per (arrival_checkin_id, registration_id)
--      with event-specific registration ID (Col C), event name (Col D), and
--      team member names (Col J) from THAT registration ONLY.
--   2. Automatically re-enqueues an already checked-in participant's existing
--      arrival when they register for another event (or when status/team_members/
--      event_id changes), without creating extra arrival_checkins rows or emails.
--   3. Tracks `dirty_seq` / `synced_seq` on `sheets_sync_queue` so a registration
--      inserted while a sync job is in-flight is NEVER lost when that job finishes.
--
-- Safety:
--   - Forward-only additive migration; never modifies historical migrations.
--   - Never modifies existing participants, registrations, arrival_checkins,
--     event_attendance, or payment records.
--   - Preserves SECURITY DEFINER, strict search_path, and service_role-only grants.
-- ==============================================================================

BEGIN;

-- ------------------------------------------------------------------------------
-- 1. Sequence-based dirty tracking on public.sheets_sync_queue (in-flight race fix)
-- ------------------------------------------------------------------------------
ALTER TABLE public.sheets_sync_queue
    ADD COLUMN IF NOT EXISTS dirty_seq BIGINT NOT NULL DEFAULT 1,
    ADD COLUMN IF NOT EXISTS synced_seq BIGINT NOT NULL DEFAULT 0;

UPDATE public.sheets_sync_queue
SET synced_seq = dirty_seq
WHERE status = 'synced' AND synced_seq < dirty_seq;

-- ------------------------------------------------------------------------------
-- 2. Re-enqueue trigger on public.registrations for already checked-in participants
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_enqueue_registration_sheets_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_arrival_id UUID;
BEGIN
    SELECT ac.id
    INTO v_arrival_id
    FROM public.arrival_checkins ac
    WHERE ac.participant_id = NEW.participant_id
    LIMIT 1;

    -- Participant has not checked in at the festival gate yet; do nothing.
    IF v_arrival_id IS NULL THEN
        RETURN NEW;
    END IF;

    INSERT INTO public.sheets_sync_queue (
        arrival_checkin_id,
        status,
        dirty_seq,
        synced_seq,
        next_retry_at,
        created_at,
        updated_at
    ) VALUES (
        v_arrival_id,
        'pending',
        1,
        0,
        now(),
        now(),
        now()
    )
    ON CONFLICT (arrival_checkin_id) DO UPDATE
    SET
        dirty_seq = public.sheets_sync_queue.dirty_seq + 1,
        -- Leave actively 'processing' lease intact; fn_complete_sheets_sync_batch
        -- checks dirty_seq > claimed_seq and immediately re-queues it.
        status = CASE
            WHEN public.sheets_sync_queue.status = 'processing' THEN 'processing'
            ELSE 'pending'
        END,
        next_retry_at = CASE
            WHEN public.sheets_sync_queue.status = 'processing' THEN public.sheets_sync_queue.next_retry_at
            ELSE now()
        END,
        last_error = CASE
            WHEN public.sheets_sync_queue.status = 'processing' THEN public.sheets_sync_queue.last_error
            ELSE NULL
        END,
        updated_at = now();

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_enqueue_registration_sheets_sync() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_enqueue_registration_sheets_sync() TO service_role;

DROP TRIGGER IF EXISTS trg_enqueue_registration_sheets_sync ON public.registrations;
CREATE TRIGGER trg_enqueue_registration_sheets_sync
    AFTER INSERT OR UPDATE OF status, team_members, event_id ON public.registrations
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_enqueue_registration_sheets_sync();

-- ------------------------------------------------------------------------------
-- 3. Update claim RPC to return dirty_seq for race-safe completion
-- ------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.fn_claim_sheets_sync_batch(INTEGER, TEXT, INTEGER);

CREATE FUNCTION public.fn_claim_sheets_sync_batch(
    p_limit INTEGER DEFAULT 50,
    p_worker_id TEXT DEFAULT 'sheets-worker',
    p_lease_seconds INTEGER DEFAULT 180
)
RETURNS TABLE (
    id UUID,
    arrival_checkin_id UUID,
    attempts INTEGER,
    dirty_seq BIGINT
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    WITH candidates AS (
        SELECT q.id
        FROM public.sheets_sync_queue q
        WHERE (
            (q.status IN ('pending', 'failed') AND q.next_retry_at <= now())
            OR (q.status = 'processing' AND q.lease_expires_at < now())
        )
          AND q.attempts < 10
        ORDER BY q.created_at ASC
        FOR UPDATE SKIP LOCKED
        LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 50), 200))
    )
    UPDATE public.sheets_sync_queue q
    SET
        status = 'processing',
        attempts = q.attempts + 1,
        processing_started_at = now(),
        lease_expires_at = now() + pg_catalog.make_interval(secs => GREATEST(30, COALESCE(p_lease_seconds, 180))),
        claimed_by = p_worker_id,
        updated_at = now()
    FROM candidates c
    WHERE q.id = c.id
    RETURNING q.id, q.arrival_checkin_id, q.attempts, q.dirty_seq;
$$;

REVOKE ALL ON FUNCTION public.fn_claim_sheets_sync_batch(INTEGER, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_claim_sheets_sync_batch(INTEGER, TEXT, INTEGER) TO service_role;

-- ------------------------------------------------------------------------------
-- 4. Race-safe completion RPC: re-queues immediately if dirty_seq advanced mid-flight
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_complete_sheets_sync_batch(
    p_worker_id TEXT,
    p_job_ids UUID[],
    p_claimed_seqs BIGINT[]
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
    v_updated INTEGER := 0;
BEGIN
    WITH claimed AS (
        SELECT
            u.job_id,
            u.claimed_seq
        FROM unnest(p_job_ids, p_claimed_seqs) AS u(job_id, claimed_seq)
    ),
    updated AS (
        UPDATE public.sheets_sync_queue q
        SET
            status = CASE
                WHEN q.dirty_seq > c.claimed_seq THEN 'pending'
                ELSE 'synced'
            END,
            synced_seq = CASE
                WHEN q.dirty_seq > c.claimed_seq THEN c.claimed_seq
                ELSE q.dirty_seq
            END,
            synced_at = CASE
                WHEN q.dirty_seq > c.claimed_seq THEN q.synced_at
                ELSE now()
            END,
            next_retry_at = CASE
                WHEN q.dirty_seq > c.claimed_seq THEN now()
                ELSE q.next_retry_at
            END,
            lease_expires_at = NULL,
            claimed_by = NULL,
            last_error = NULL,
            updated_at = now()
        FROM claimed c
        WHERE q.id = c.job_id
          AND q.claimed_by = p_worker_id
        RETURNING 1
    )
    SELECT count(*) INTO v_updated FROM updated;

    RETURN v_updated;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_complete_sheets_sync_batch(TEXT, UUID[], BIGINT[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_complete_sheets_sync_batch(TEXT, UUID[], BIGINT[]) TO service_role;

-- ------------------------------------------------------------------------------
-- 5. Event-wise RPC: one row per (arrival_checkin_id, registration_id)
-- ------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.fn_get_arrival_sheets_rows(UUID[]);

CREATE FUNCTION public.fn_get_arrival_sheets_rows(
    p_arrival_checkin_ids UUID[]
)
RETURNS TABLE (
    arrival_checkin_id UUID,
    participant_name TEXT,
    participant_code TEXT,
    registration_ids TEXT,
    event_names TEXT,
    team_name TEXT,
    checkin_date_ist TEXT,
    checkin_time_ist TEXT,
    checkin_method TEXT,
    team_member_names TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    SELECT
        ac.id AS arrival_checkin_id,
        p.name AS participant_name,
        p.participant_code AS participant_code,
        COALESCE(r.id::TEXT, '') AS registration_ids,
        COALESCE(e.name, '') AS event_names,
        NULL::TEXT AS team_name,
        pg_catalog.to_char(ac.checked_in_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD') AS checkin_date_ist,
        pg_catalog.to_char(ac.checked_in_at AT TIME ZONE 'Asia/Kolkata', 'HH24:MI:SS') AS checkin_time_ist,
        CASE LOWER(TRIM(COALESCE(ac.source, 'qr')))
            WHEN 'qr' THEN 'QR'
            WHEN 'spot' THEN 'Spot Registration'
            WHEN 'spot_registration' THEN 'Spot Registration'
            ELSE COALESCE(NULLIF(TRIM(ac.source), ''), 'QR')
        END AS checkin_method,
        COALESCE(member_agg.team_member_names, '') AS team_member_names
    FROM public.arrival_checkins ac
    JOIN public.participants p
        ON p.id = ac.participant_id
    LEFT JOIN public.registrations r
        ON r.participant_id = ac.participant_id
       AND r.status = 'registered'
    LEFT JOIN public.events e
        ON e.id = r.event_id
    LEFT JOIN LATERAL (
        -- Strictly scoped to THIS registration's team_members JSONB array.
        -- Never aggregates across events, never excludes same-name teammates.
        SELECT pg_catalog.string_agg(TRIM(elem.val ->> 'name'), ', ' ORDER BY elem.ord ASC) AS team_member_names
        FROM pg_catalog.jsonb_array_elements(
            CASE
                WHEN r.id IS NOT NULL AND pg_catalog.jsonb_typeof(r.team_members) = 'array' THEN r.team_members
                ELSE '[]'::JSONB
            END
        ) WITH ORDINALITY AS elem(val, ord)
        WHERE pg_catalog.jsonb_typeof(elem.val) = 'object'
          AND pg_catalog.jsonb_typeof(elem.val -> 'name') = 'string'
          AND TRIM(elem.val ->> 'name') <> ''
    ) member_agg ON true
    WHERE ac.id = ANY(p_arrival_checkin_ids)
    ORDER BY ac.checked_in_at ASC, ac.id ASC, r.registered_at ASC NULLS FIRST, r.id ASC NULLS FIRST;
$$;

REVOKE ALL ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) TO service_role;

COMMIT;
