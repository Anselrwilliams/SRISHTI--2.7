-- ==============================================================================
-- SRISHTI 2.7 — v1.0.9 Additive Migration
-- 1. Automatic festival gate arrival check-in inside fn_create_spot_registration
-- 2. Durable confirmation email delivery tracking (spot_registration_emails)
-- 3. Durable Google Sheets festival-arrival backup queue (sheets_sync_queue)
-- ==============================================================================
-- Safety:
--   - Additive only: never rewrites historical migrations.
--   - Preserves existing event names, fees, payment checks, RLS, and triggers.
--   - NEVER creates event_attendance as a side effect of Spot Registration.
--   - NEVER exposes sync queues or email delivery records to anon/authenticated.
-- ==============================================================================

BEGIN;

-- ------------------------------------------------------------------------------
-- 1. Durable Spot Registration Confirmation Email Tracking
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.spot_registration_emails (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    registration_id UUID NOT NULL UNIQUE REFERENCES public.registrations(id) ON DELETE CASCADE,
    participant_id UUID NOT NULL REFERENCES public.participants(id) ON DELETE CASCADE,
    recipient_email TEXT,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'sending', 'sent', 'failed', 'skipped')),
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_retry_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    processing_started_at TIMESTAMPTZ,
    lease_expires_at TIMESTAMPTZ,
    claimed_by TEXT,
    last_error TEXT,
    sent_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_spot_registration_emails_due
    ON public.spot_registration_emails (status, next_retry_at, lease_expires_at)
    WHERE status IN ('pending', 'failed', 'sending');

ALTER TABLE public.spot_registration_emails ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.spot_registration_emails FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.spot_registration_emails TO service_role;

-- Atomic single-registration email claim (prevents spot-register + retry-worker races).
-- Recovers expired 'sending' leases without touching active claims or 'sent' rows.
CREATE OR REPLACE FUNCTION public.fn_claim_spot_registration_email(
    p_registration_id UUID,
    p_worker_id TEXT,
    p_lease_seconds INTEGER DEFAULT 120
)
RETURNS TABLE (
    id UUID,
    registration_id UUID,
    participant_id UUID,
    recipient_email TEXT,
    attempts INTEGER
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    WITH candidate AS (
        SELECT e.id
        FROM public.spot_registration_emails e
        WHERE e.registration_id = p_registration_id
          AND (
              (e.status IN ('pending', 'failed') AND e.next_retry_at <= now())
              OR (e.status = 'sending' AND e.lease_expires_at < now())
          )
          AND e.attempts < 10
        FOR UPDATE SKIP LOCKED
        LIMIT 1
    )
    UPDATE public.spot_registration_emails e
    SET
        status = 'sending',
        attempts = e.attempts + 1,
        processing_started_at = now(),
        lease_expires_at = now() + pg_catalog.make_interval(secs => GREATEST(30, COALESCE(p_lease_seconds, 120))),
        claimed_by = p_worker_id,
        updated_at = now()
    FROM candidate c
    WHERE e.id = c.id
    RETURNING e.id, e.registration_id, e.participant_id, e.recipient_email, e.attempts;
$$;

REVOKE ALL ON FUNCTION public.fn_claim_spot_registration_email(UUID, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_claim_spot_registration_email(UUID, TEXT, INTEGER) TO service_role;

-- Atomic batch claim for retry-spot-emails worker.
CREATE OR REPLACE FUNCTION public.fn_claim_due_spot_emails(
    p_limit INTEGER DEFAULT 25,
    p_worker_id TEXT DEFAULT 'retry-worker',
    p_lease_seconds INTEGER DEFAULT 120
)
RETURNS TABLE (
    id UUID,
    registration_id UUID,
    participant_id UUID,
    recipient_email TEXT,
    attempts INTEGER
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    WITH candidates AS (
        SELECT e.id
        FROM public.spot_registration_emails e
        WHERE (
            (e.status IN ('pending', 'failed') AND e.next_retry_at <= now())
            OR (e.status = 'sending' AND e.lease_expires_at < now())
        )
          AND e.attempts < 10
        ORDER BY e.created_at ASC
        FOR UPDATE SKIP LOCKED
        LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 25), 100))
    )
    UPDATE public.spot_registration_emails e
    SET
        status = 'sending',
        attempts = e.attempts + 1,
        processing_started_at = now(),
        lease_expires_at = now() + pg_catalog.make_interval(secs => GREATEST(30, COALESCE(p_lease_seconds, 120))),
        claimed_by = p_worker_id,
        updated_at = now()
    FROM candidates c
    WHERE e.id = c.id
    RETURNING e.id, e.registration_id, e.participant_id, e.recipient_email, e.attempts;
$$;

REVOKE ALL ON FUNCTION public.fn_claim_due_spot_emails(INTEGER, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_claim_due_spot_emails(INTEGER, TEXT, INTEGER) TO service_role;

-- ------------------------------------------------------------------------------
-- 2. Durable Google Sheets Sync Queue (Festival Gate Arrivals ONLY)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.sheets_sync_queue (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    arrival_checkin_id UUID NOT NULL UNIQUE REFERENCES public.arrival_checkins(id) ON DELETE CASCADE,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'processing', 'synced', 'failed')),
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_retry_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    processing_started_at TIMESTAMPTZ,
    lease_expires_at TIMESTAMPTZ,
    claimed_by TEXT,
    last_error TEXT,
    synced_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_sheets_sync_queue_due
    ON public.sheets_sync_queue (status, next_retry_at, lease_expires_at)
    WHERE status IN ('pending', 'failed', 'processing');

ALTER TABLE public.sheets_sync_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sheets_sync_queue FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.sheets_sync_queue TO service_role;

-- Atomic batch claim for sync-arrival-sheets worker.
-- Guarantees only one worker claims a job at a time and recovers expired
-- 'processing' leases without resetting actively running jobs.
CREATE OR REPLACE FUNCTION public.fn_claim_sheets_sync_batch(
    p_limit INTEGER DEFAULT 50,
    p_worker_id TEXT DEFAULT 'sheets-worker',
    p_lease_seconds INTEGER DEFAULT 180
)
RETURNS TABLE (
    id UUID,
    arrival_checkin_id UUID,
    attempts INTEGER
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
    RETURNING q.id, q.arrival_checkin_id, q.attempts;
$$;

REVOKE ALL ON FUNCTION public.fn_claim_sheets_sync_batch(INTEGER, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_claim_sheets_sync_batch(INTEGER, TEXT, INTEGER) TO service_role;

-- Enqueue trigger for BOTH source='qr' and source='spot' festival arrivals.
-- Never slows down or blocks gate check-in; duplicates are ignored idempotently.
CREATE OR REPLACE FUNCTION public.fn_enqueue_arrival_sheets_sync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    INSERT INTO public.sheets_sync_queue (
        arrival_checkin_id,
        status,
        next_retry_at,
        created_at,
        updated_at
    ) VALUES (
        NEW.id,
        'pending',
        now(),
        now(),
        now()
    )
    ON CONFLICT (arrival_checkin_id) DO NOTHING;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_enqueue_arrival_sheets_sync() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_enqueue_arrival_sheets_sync() TO service_role;

DROP TRIGGER IF EXISTS trg_enqueue_arrival_sheets_sync ON public.arrival_checkins;
CREATE TRIGGER trg_enqueue_arrival_sheets_sync
    AFTER INSERT ON public.arrival_checkins
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_enqueue_arrival_sheets_sync();

-- ------------------------------------------------------------------------------
-- 3. Server-Side Helper RPC: Fetch Approved 9-Column Arrival Rows for Sheets
-- ------------------------------------------------------------------------------
-- Excludes:
--   - event_attendance
--   - registrations without an arrival_checkins row
--   - all payment columns and payment details
CREATE OR REPLACE FUNCTION public.fn_get_arrival_sheets_rows(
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
    checkin_method TEXT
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
        COALESCE(reg_agg.registration_ids, '') AS registration_ids,
        COALESCE(reg_agg.event_names, '') AS event_names,
        NULL::TEXT AS team_name,
        pg_catalog.to_char(ac.checked_in_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD') AS checkin_date_ist,
        pg_catalog.to_char(ac.checked_in_at AT TIME ZONE 'Asia/Kolkata', 'HH24:MI:SS') AS checkin_time_ist,
        CASE LOWER(TRIM(COALESCE(ac.source, 'qr')))
            WHEN 'qr' THEN 'QR'
            WHEN 'spot' THEN 'Spot Registration'
            WHEN 'spot_registration' THEN 'Spot Registration'
            ELSE COALESCE(NULLIF(TRIM(ac.source), ''), 'QR')
        END AS checkin_method
    FROM public.arrival_checkins ac
    JOIN public.participants p
        ON p.id = ac.participant_id
    LEFT JOIN LATERAL (
        SELECT
            pg_catalog.string_agg(DISTINCT r.id::TEXT, ', ' ORDER BY r.id::TEXT) AS registration_ids,
            pg_catalog.string_agg(DISTINCT e.name, ', ' ORDER BY e.name) AS event_names
        FROM public.registrations r
        JOIN public.events e
            ON e.id = r.event_id
        WHERE r.participant_id = ac.participant_id
          AND r.status = 'registered'
    ) reg_agg ON true
    WHERE ac.id = ANY(p_arrival_checkin_ids)
    ORDER BY ac.checked_in_at ASC, ac.id ASC;
$$;

REVOKE ALL ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) TO service_role;

-- ------------------------------------------------------------------------------
-- 4. Update fn_create_spot_registration (Atomic Auto Gate Arrival + Email Job)
-- ------------------------------------------------------------------------------
-- Preserves all v1.0.8 authorization, validation, team size, official fee,
-- payment verification, participant resolution, and duplicate checks.
-- Adds inside the SAME transaction:
--   a) Idempotent INSERT into public.arrival_checkins (source = 'spot',
--      checked_in_by = v_coordinator.id). Never touches public.event_attendance.
--   b) Durable email queue row in public.spot_registration_emails ('pending'
--      when participant has a valid-looking email, 'skipped' otherwise).
CREATE OR REPLACE FUNCTION public.fn_create_spot_registration(
    p_coordinator_auth_id UUID,
    p_event_id UUID,
    p_participant_name TEXT,
    p_participant_phone TEXT,
    p_participant_email TEXT,
    p_participant_college TEXT,
    p_participant_department TEXT DEFAULT 'General',
    p_participant_year TEXT DEFAULT '1st Year',
    p_team_members JSONB DEFAULT '[]'::JSONB,
    p_payment_method TEXT DEFAULT 'cash',
    p_payment_amount NUMERIC DEFAULT NULL,
    p_payment_reference TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_coordinator RECORD;
    v_event RECORD;
    v_participant RECORD;
    v_clean_phone TEXT;
    v_clean_email TEXT;
    v_clean_name TEXT;
    v_clean_college TEXT;
    v_participant_id UUID;
    v_participant_code TEXT;
    v_registration_id UUID;
    v_official_fee NUMERIC(10,2);
    v_total_team_size INTEGER;
    v_team_array JSONB;
    v_sanitized_reference TEXT;
    v_arrival RECORD;
    v_arrival_created BOOLEAN := false;
    v_recipient_email TEXT;
    v_email_status TEXT;
BEGIN
    -- 1. Validate Coordinator Identity & Roles
    IF p_coordinator_auth_id IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: Authentication required' USING ERRCODE = '28000';
    END IF;

    SELECT id, name, username, role, status
    INTO v_coordinator
    FROM public.volunteers
    WHERE auth_user_id = p_coordinator_auth_id;

    IF v_coordinator.id IS NULL THEN
        RAISE EXCEPTION 'UNAUTHORIZED: Coordinator volunteer record not found' USING ERRCODE = '28000';
    END IF;

    IF v_coordinator.status != 'active' THEN
        RAISE EXCEPTION 'FORBIDDEN: Volunteer account is inactive' USING ERRCODE = '28001';
    END IF;

    IF v_coordinator.role NOT IN ('registration', 'admin') THEN
        RAISE EXCEPTION 'FORBIDDEN: Only Registration Coordinators and Admins can perform Spot Registration' USING ERRCODE = '28002';
    END IF;

    -- 2. Validate Event & Capacity/Availability (Row Lock)
    SELECT id, event_code, name, category, venue, date, start_time, end_time,
           status, registration_type, max_team_size, registration_fee, is_spot_registration_enabled
    INTO v_event
    FROM public.events
    WHERE id = p_event_id
    FOR SHARE;

    IF v_event.id IS NULL THEN
        RAISE EXCEPTION 'EVENT_NOT_FOUND: Selected event does not exist' USING ERRCODE = 'P0002';
    END IF;

    IF v_event.status ILIKE 'cancelled' THEN
        RAISE EXCEPTION 'EVENT_UNAVAILABLE: Event has been cancelled' USING ERRCODE = '22023';
    END IF;

    IF v_event.is_spot_registration_enabled IS FALSE THEN
        RAISE EXCEPTION 'SPOT_REGISTRATION_DISABLED: Spot registration is closed for this event' USING ERRCODE = '22024';
    END IF;

    -- 3. Validate Inputs
    v_clean_name := TRIM(p_participant_name);
    v_clean_phone := TRIM(p_participant_phone);
    v_clean_email := LOWER(TRIM(COALESCE(p_participant_email, '')));
    v_clean_college := TRIM(p_participant_college);

    IF v_clean_name = '' THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Full name is required' USING ERRCODE = '22000';
    END IF;

    IF v_clean_phone = '' THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: Phone number is required' USING ERRCODE = '22000';
    END IF;

    IF v_clean_college = '' THEN
        RAISE EXCEPTION 'VALIDATION_ERROR: College name is required' USING ERRCODE = '22000';
    END IF;

    -- 4. Validate Team Size & Rules
    v_team_array := COALESCE(p_team_members, '[]'::JSONB);

    IF jsonb_typeof(v_team_array) != 'array' THEN
        RAISE EXCEPTION 'INVALID_TEAM_ROSTER: team_members must be a JSON array' USING ERRCODE = '22025';
    END IF;

    v_total_team_size := 1 + jsonb_array_length(v_team_array);

    IF v_event.registration_type = 'individual' AND v_total_team_size > 1 THEN
        RAISE EXCEPTION 'INVALID_TEAM_SIZE: Individual events allow only 1 participant' USING ERRCODE = '22025';
    END IF;

    IF v_total_team_size > COALESCE(v_event.max_team_size, 4) THEN
        RAISE EXCEPTION 'TEAM_LIMIT_EXCEEDED: Team size exceeds maximum limit of %', v_event.max_team_size USING ERRCODE = '22026';
    END IF;

    -- 5. Validate Payment Method & Official Fee
    p_payment_method := LOWER(TRIM(p_payment_method));
    IF p_payment_method NOT IN ('cash', 'upi', 'waived') THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: Supported payment methods are cash or upi' USING ERRCODE = '22027';
    END IF;

    v_official_fee := COALESCE(v_event.registration_fee, 0.00);

    -- Ensure payment amount strictly matches the official event fee (NULL is rejected)
    IF p_payment_amount IS NULL OR p_payment_amount != v_official_fee THEN
        RAISE EXCEPTION 'PAYMENT_MISMATCH: Provided amount does not match official event fee (₹%)', v_official_fee
        USING ERRCODE = '22028';
    END IF;

    -- Reference validation
    IF p_payment_method = 'upi' THEN
        v_sanitized_reference := TRIM(COALESCE(p_payment_reference, ''));
        IF v_sanitized_reference = '' THEN
            RAISE EXCEPTION 'MISSING_PAYMENT_REFERENCE: UPI reference is required' USING ERRCODE = '22029';
        END IF;
    ELSIF p_payment_method = 'cash' THEN
        v_sanitized_reference := COALESCE(NULLIF(TRIM(p_payment_reference), ''), 'CASH-VERIFIED');
    ELSE
        v_sanitized_reference := 'FEE-WAIVED';
    END IF;

    -- 6. Participant Resolution (Find Existing by Phone or Email)
    SELECT id, participant_code, name, email, phone, college
    INTO v_participant
    FROM public.participants
    WHERE (v_clean_phone != '' AND phone = v_clean_phone)
       OR (v_clean_email != '' AND LOWER(email) = v_clean_email)
    LIMIT 1;

    IF v_participant.id IS NOT NULL THEN
        v_participant_id := v_participant.id;
        v_participant_code := v_participant.participant_code;
        v_recipient_email := COALESCE(NULLIF(LOWER(TRIM(v_participant.email)), ''), NULLIF(v_clean_email, ''));

        -- Check if already registered for this event
        IF EXISTS (
            SELECT 1 FROM public.registrations
            WHERE participant_id = v_participant_id
              AND event_id = p_event_id
              AND status = 'registered'
        ) THEN
            RAISE EXCEPTION 'DUPLICATE_REGISTRATION: Participant % is already registered for %', v_participant_code, v_event.name USING ERRCODE = '23505';
        END IF;
    ELSE
        -- Generate collision-safe participant code
        v_participant_code := public.fn_generate_participant_code();
        v_recipient_email := NULLIF(v_clean_email, '');

        -- Insert Participant atomically
        INSERT INTO public.participants (
            participant_code,
            name,
            email,
            phone,
            college,
            department,
            year,
            created_at,
            updated_at
        ) VALUES (
            v_participant_code,
            v_clean_name,
            v_clean_email,
            v_clean_phone,
            v_clean_college,
            COALESCE(p_participant_department, 'General'),
            COALESCE(p_participant_year, '1st Year'),
            now(),
            now()
        ) RETURNING id INTO v_participant_id;
    END IF;

    -- 7. Insert Registration Record
    INSERT INTO public.registrations (
        participant_id,
        event_id,
        status,
        registration_source,
        registered_by,
        payment_status,
        payment_method,
        payment_amount,
        payment_reference,
        payment_verified_by,
        payment_verified_at,
        team_members,
        registered_at,
        updated_at
    ) VALUES (
        v_participant_id,
        p_event_id,
        'registered',
        'spot',
        v_coordinator.id,
        'verified',
        p_payment_method,
        v_official_fee,
        v_sanitized_reference,
        v_coordinator.id,
        now(),
        v_team_array,
        now(),
        now()
    ) RETURNING id INTO v_registration_id;

    -- 8. Automatic Festival Gate Arrival Check-in (Same Transaction, Idempotent)
    -- Only records public.arrival_checkins (source = 'spot').
    -- Never records public.event_attendance.
    -- Existing source = 'qr' arrivals are preserved untouched via ON CONFLICT DO NOTHING.
    INSERT INTO public.arrival_checkins (
        participant_id,
        checked_in_by,
        checked_in_at,
        source,
        notes,
        created_at
    ) VALUES (
        v_participant_id,
        v_coordinator.id,
        now(),
        'spot',
        'Auto check-in on Spot Registration (' || v_registration_id::TEXT || ')',
        now()
    )
    ON CONFLICT (participant_id) DO NOTHING
    RETURNING id, checked_in_at, source INTO v_arrival;

    IF v_arrival.id IS NOT NULL THEN
        v_arrival_created := true;
    ELSE
        SELECT id, checked_in_at, source
        INTO v_arrival
        FROM public.arrival_checkins
        WHERE participant_id = v_participant_id;
    END IF;

    -- 9. Durable Email Delivery Tracking Row (1 row per registration_id)
    IF v_recipient_email IS NOT NULL AND v_recipient_email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN
        v_email_status := 'pending';
    ELSE
        v_email_status := 'skipped';
    END IF;

    INSERT INTO public.spot_registration_emails (
        registration_id,
        participant_id,
        recipient_email,
        status,
        next_retry_at,
        last_error,
        created_at,
        updated_at
    ) VALUES (
        v_registration_id,
        v_participant_id,
        v_recipient_email,
        v_email_status,
        now(),
        CASE WHEN v_email_status = 'skipped' THEN 'No valid participant email address provided' ELSE NULL END,
        now(),
        now()
    )
    ON CONFLICT (registration_id) DO NOTHING;

    -- 10. Return Complete Atomic Registration Result
    RETURN jsonb_build_object(
        'success', true,
        'data', jsonb_build_object(
            'participant_id', v_participant_id,
            'participant_code', v_participant_code,
            'registration_id', v_registration_id,
            'event_id', v_event.id,
            'event_code', v_event.event_code,
            'event_name', v_event.name,
            'registered_at', now(),
            'status', 'registered',
            'payment_status', 'verified',
            'payment_method', p_payment_method,
            'payment_amount', v_official_fee,
            'arrival_checked_in', true,
            'arrival_checkin_created', v_arrival_created,
            'arrival_checkin_id', v_arrival.id,
            'arrival_source', v_arrival.source,
            'email_status', v_email_status,
            'recipient_email', v_recipient_email,
            'registered_by', jsonb_build_object(
                'volunteer_id', v_coordinator.id,
                'name', v_coordinator.name,
                'role', v_coordinator.role
            )
        )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_create_spot_registration FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_create_spot_registration TO service_role;

COMMIT;

