-- ==============================================================================
-- SRISHTI 2.7 — v1.0.10 Additive Migration
-- 1. Add public.events.min_team_size and public.events.coordinators
-- 2. Add public.registrations.payment_upi_id (approved 3 UPI destinations)
-- 3. Update the 5 competition events (authoritative live event_code mapping)
--    with end_time = NULL (merchandise SRI27-PLUSH & SRI27-TEE untouched)
-- 4. Update fn_create_spot_registration with min/max team-size checks,
--    per-member college validation/trimming, and optional p_payment_upi_id
--    (preserves v1.0.9 12-arg compatibility via DEFAULT NULL, auto check-in,
--     email tracking, Sheets sync, RLS, and service_role-only grants).
-- ==============================================================================
-- DO NOT MODIFY HISTORICAL MIGRATIONS.
-- APPLY ONLY TO ISOLATED TEST DB FIRST; PRODUCTION REQUIRES SEPARATE APPROVAL.
-- ==============================================================================

BEGIN;

-- ------------------------------------------------------------------------------
-- 1. public.events: min_team_size & coordinators display metadata
-- ------------------------------------------------------------------------------
ALTER TABLE public.events
    ADD COLUMN IF NOT EXISTS min_team_size INTEGER NOT NULL DEFAULT 1,
    ADD COLUMN IF NOT EXISTS coordinators TEXT NULL;

ALTER TABLE public.events
    DROP CONSTRAINT IF EXISTS events_min_team_size_check,
    ADD CONSTRAINT events_min_team_size_check CHECK (min_team_size >= 1);

ALTER TABLE public.events
    DROP CONSTRAINT IF EXISTS events_team_size_bounds_check,
    ADD CONSTRAINT events_team_size_bounds_check CHECK (min_team_size <= COALESCE(max_team_size, 1));

-- Ensure registration_type supports 'both' (already present in production)
ALTER TABLE public.events
    DROP CONSTRAINT IF EXISTS events_registration_type_check,
    ADD CONSTRAINT events_registration_type_check
        CHECK (registration_type IN ('individual', 'team', 'both'));

-- ------------------------------------------------------------------------------
-- 2. public.registrations: separate nullable payment_upi_id
-- ------------------------------------------------------------------------------
-- Preserves existing payment_reference and all historical payment records (NULL).
ALTER TABLE public.registrations
    ADD COLUMN IF NOT EXISTS payment_upi_id TEXT NULL;

ALTER TABLE public.registrations
    DROP CONSTRAINT IF EXISTS registrations_payment_upi_id_check,
    ADD CONSTRAINT registrations_payment_upi_id_check
        CHECK (
            payment_upi_id IS NULL
            OR payment_upi_id IN (
                'abhiramcs2007@okicici',
                'nivedpavery@oksbi',
                'alansaj003@okicici'
            )
        );

ALTER TABLE public.registrations
    DROP CONSTRAINT IF EXISTS registrations_cash_no_upi_id_check,
    ADD CONSTRAINT registrations_cash_no_upi_id_check
        CHECK (
            payment_method IS DISTINCT FROM 'cash'
            OR payment_upi_id IS NULL
        );

-- ------------------------------------------------------------------------------
-- 3. Update the 5 competition events (verified production event_code mapping)
--    Preserves event IDs, event codes, dates, registration fees, and merch.
--    Clears placeholder 12:00:00 end_time to NULL.
-- ------------------------------------------------------------------------------
UPDATE public.events
SET coordinators = 'Abhiram & Akash',
    start_time = TIME '10:00:00',
    end_time = NULL,
    venue = 'CCD Hall',
    registration_type = 'both',
    min_team_size = 1,
    max_team_size = 5,
    updated_at = now()
WHERE event_code = 'SRI17-TRACE';

UPDATE public.events
SET coordinators = 'Anna & Meera',
    start_time = TIME '09:00:00',
    end_time = NULL,
    venue = '1st Year Class and CS Lab',
    registration_type = 'team',
    min_team_size = 2,
    max_team_size = 2,
    updated_at = now()
WHERE event_code = 'SRI27-CODE';

UPDATE public.events
SET coordinators = 'Gift & Nandana',
    start_time = TIME '09:00:00',
    end_time = NULL,
    venue = 'Medlycott Hall',
    registration_type = 'team',
    min_team_size = 5,
    max_team_size = 5,
    updated_at = now()
WHERE event_code = 'SRI27-HUNT';

UPDATE public.events
SET coordinators = 'Sreyesh & Vandana',
    start_time = TIME '09:45:00',
    end_time = NULL,
    venue = '2nd & 3rd Year Class, Menachery Hall',
    registration_type = 'both',
    min_team_size = 1,
    max_team_size = 2,
    updated_at = now()
WHERE event_code = 'SRI27-QUIZ';

UPDATE public.events
SET coordinators = 'Haifa & Krishna',
    start_time = TIME '13:30:00',
    end_time = NULL,
    venue = 'CS Lab (UG)',
    registration_type = 'team',
    min_team_size = 2,
    max_team_size = 2,
    updated_at = now()
WHERE event_code = 'SRI27-RELAY';

-- ------------------------------------------------------------------------------
-- 4. Update fn_create_spot_registration (drop 12-arg to avoid ambiguous overloads;
--    13th parameter p_payment_upi_id defaults to NULL for v1.0.9 compatibility).
-- ------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.fn_create_spot_registration(
    UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT
);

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
    p_payment_reference TEXT DEFAULT NULL,
    p_payment_upi_id TEXT DEFAULT NULL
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
    v_min_team_size INTEGER;
    v_max_team_size INTEGER;
    v_total_team_size INTEGER;
    v_team_array JSONB;
    v_sanitized_team JSONB := '[]'::JSONB;
    v_member JSONB;
    v_m_name TEXT;
    v_m_phone TEXT;
    v_m_email TEXT;
    v_m_college TEXT;
    v_m_year TEXT;
    v_m_roll TEXT;
    v_sanitized_reference TEXT;
    v_clean_upi_id TEXT;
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
           status, registration_type, min_team_size, max_team_size, registration_fee,
           is_spot_registration_enabled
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

    -- 3. Validate Leader Inputs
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

    -- 4. Validate Team Size (Authoritative Min & Max) & Sanitize Team Members
    v_team_array := COALESCE(p_team_members, '[]'::JSONB);

    IF jsonb_typeof(v_team_array) != 'array' THEN
        RAISE EXCEPTION 'INVALID_TEAM_ROSTER: team_members must be a JSON array' USING ERRCODE = '22025';
    END IF;

    v_max_team_size := GREATEST(1, COALESCE(v_event.max_team_size, 1));
    v_min_team_size := GREATEST(1, LEAST(COALESCE(v_event.min_team_size, 1), v_max_team_size));
    v_total_team_size := 1 + jsonb_array_length(v_team_array);

    IF v_event.registration_type = 'individual' AND v_total_team_size > 1 THEN
        RAISE EXCEPTION 'INVALID_TEAM_SIZE: Individual events allow only 1 participant' USING ERRCODE = '22025';
    END IF;

    IF v_total_team_size < v_min_team_size THEN
        RAISE EXCEPTION 'TEAM_LIMIT_UNDERSIZED: % requires at least % participant(s)', v_event.name, v_min_team_size USING ERRCODE = '22026';
    END IF;

    IF v_total_team_size > v_max_team_size THEN
        RAISE EXCEPTION 'TEAM_LIMIT_EXCEEDED: Team size exceeds maximum limit of % for %', v_max_team_size, v_event.name USING ERRCODE = '22026';
    END IF;

    -- Validate & normalize each additional team member (strips UI-only checkbox flags)
    FOR v_member IN SELECT value FROM jsonb_array_elements(v_team_array)
    LOOP
        IF jsonb_typeof(v_member) != 'object' THEN
            RAISE EXCEPTION 'INVALID_TEAM_ROSTER: Each team member must be a JSON object' USING ERRCODE = '22025';
        END IF;

        v_m_name := TRIM(COALESCE(v_member->>'name', ''));
        v_m_phone := TRIM(COALESCE(v_member->>'phone', ''));
        v_m_email := NULLIF(LOWER(TRIM(COALESCE(v_member->>'email', ''))), '');
        v_m_college := TRIM(COALESCE(v_member->>'college', ''));
        v_m_year := NULLIF(TRIM(COALESCE(v_member->>'year', '')), '');
        v_m_roll := NULLIF(TRIM(COALESCE(v_member->>'roll', '')), '');

        IF v_m_name = '' THEN
            RAISE EXCEPTION 'VALIDATION_ERROR: Every team member must include a name' USING ERRCODE = '22000';
        END IF;

        IF v_m_phone = '' THEN
            RAISE EXCEPTION 'VALIDATION_ERROR: Every team member must include a phone number' USING ERRCODE = '22000';
        END IF;

        IF v_m_college = '' THEN
            RAISE EXCEPTION 'VALIDATION_ERROR: Every team member must include a college name' USING ERRCODE = '22000';
        END IF;

        v_sanitized_team := v_sanitized_team || jsonb_build_array(
            jsonb_strip_nulls(
                jsonb_build_object(
                    'name', v_m_name,
                    'phone', v_m_phone,
                    'college', v_m_college,
                    'email', v_m_email,
                    'year', v_m_year,
                    'roll', v_m_roll
                )
            )
        );
    END LOOP;

    -- 5. Validate Payment Method, Official Fee & Approved UPI Destination
    p_payment_method := LOWER(TRIM(p_payment_method));
    IF p_payment_method NOT IN ('cash', 'upi', 'waived') THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: Supported payment methods are cash or upi' USING ERRCODE = '22027';
    END IF;

    v_official_fee := COALESCE(v_event.registration_fee, 0.00);

    IF p_payment_amount IS NULL OR p_payment_amount != v_official_fee THEN
        RAISE EXCEPTION 'PAYMENT_MISMATCH: Provided amount does not match official event fee (₹%)', v_official_fee
        USING ERRCODE = '22028';
    END IF;

    v_clean_upi_id := NULLIF(LOWER(TRIM(COALESCE(p_payment_upi_id, ''))), '');

    IF p_payment_method = 'upi' THEN
        v_sanitized_reference := TRIM(COALESCE(p_payment_reference, ''));
        IF v_sanitized_reference = '' THEN
            RAISE EXCEPTION 'MISSING_PAYMENT_REFERENCE: UPI reference is required' USING ERRCODE = '22029';
        END IF;
        -- Optional for legacy v1.0.9 clients (NULL allowed); if supplied, must be approved.
        IF v_clean_upi_id IS NOT NULL AND v_clean_upi_id NOT IN (
            'abhiramcs2007@okicici',
            'nivedpavery@oksbi',
            'alansaj003@okicici'
        ) THEN
            RAISE EXCEPTION 'INVALID_UPI_DESTINATION: Selected UPI account is not approved' USING ERRCODE = '22030';
        END IF;
    ELSIF p_payment_method = 'cash' THEN
        IF v_clean_upi_id IS NOT NULL THEN
            RAISE EXCEPTION 'INVALID_UPI_DESTINATION: Cash payments must not include a UPI destination' USING ERRCODE = '22030';
        END IF;
        v_sanitized_reference := COALESCE(NULLIF(TRIM(p_payment_reference), ''), 'CASH-VERIFIED');
    ELSE
        IF v_clean_upi_id IS NOT NULL THEN
            RAISE EXCEPTION 'INVALID_UPI_DESTINATION: Waived payments must not include a UPI destination' USING ERRCODE = '22030';
        END IF;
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

        IF EXISTS (
            SELECT 1 FROM public.registrations
            WHERE participant_id = v_participant_id
              AND event_id = p_event_id
              AND status = 'registered'
        ) THEN
            RAISE EXCEPTION 'DUPLICATE_REGISTRATION: Participant % is already registered for %', v_participant_code, v_event.name USING ERRCODE = '23505';
        END IF;
    ELSE
        v_participant_code := public.fn_generate_participant_code();
        v_recipient_email := NULLIF(v_clean_email, '');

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

    -- 7. Insert Registration Record (preserves payment_reference separately from payment_upi_id)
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
        payment_upi_id,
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
        v_clean_upi_id,
        v_coordinator.id,
        now(),
        v_sanitized_team,
        now(),
        now()
    ) RETURNING id INTO v_registration_id;

    -- 8. Automatic Festival Gate Arrival Check-in (Same Transaction, Idempotent)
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
            'payment_upi_id', v_clean_upi_id,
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

REVOKE ALL ON FUNCTION public.fn_create_spot_registration(
    UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT, TEXT
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.fn_create_spot_registration(
    UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT, TEXT
) TO service_role;

COMMIT;

