-- ==============================================================================
-- SRISHTI 2.7 — Additive Migration: Add `team_member_names` to Google Sheets Sync
-- Scope: Festival gate arrivals ONLY (`public.arrival_checkins`).
-- Appends Column J (`Team Member Names`) to `Fest Check-ins` without reordering
-- or renaming existing Columns A:I. Column I (`Arrival Check-in UUID`) remains
-- the technical idempotency key.
--
-- Safety:
--   - Additive/read-only RPC update; never modifies registrations, participants,
--     arrival_checkins, event_attendance, payment records, or sheets_sync_queue.
--   - Preserves SECURITY DEFINER, strict search_path, and service_role-only access.
--   - Does NOT exclude teammates who share the leader's name.
--   - Preserves multiple teammates who share the same name within a team.
--   - Across different registrations, deduplicates only when BOTH name AND a
--     non-empty identifier (phone or email) match.
--   - Does NOT execute any backfill automatically.
-- ==============================================================================

BEGIN;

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
        END AS checkin_method,
        COALESCE(member_agg.team_member_names, '') AS team_member_names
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
    LEFT JOIN LATERAL (
        -- `registrations.team_members` contains ONLY additional members (never the leader).
        -- Preserve teammates who share the leader's name or share a name with each other.
        -- Across separate registrations, collapse duplicates only when name AND a non-empty
        -- phone or email identifier match.
        SELECT pg_catalog.string_agg(
            dedup.member_name,
            ', '
            ORDER BY dedup.registered_at ASC, dedup.reg_id ASC, dedup.ord ASC
        ) AS team_member_names
        FROM (
            SELECT
                raw_members.member_name,
                raw_members.registered_at,
                raw_members.reg_id,
                raw_members.ord
            FROM (
                SELECT
                    TRIM(elem.val ->> 'name') AS member_name,
                    CASE
                        WHEN pg_catalog.jsonb_typeof(elem.val -> 'phone') = 'string'
                            THEN NULLIF(TRIM(elem.val ->> 'phone'), '')
                        ELSE NULL
                    END AS member_phone,
                    CASE
                        WHEN pg_catalog.jsonb_typeof(elem.val -> 'email') = 'string'
                            THEN NULLIF(LOWER(TRIM(elem.val ->> 'email')), '')
                        ELSE NULL
                    END AS member_email,
                    r.registered_at,
                    r.id AS reg_id,
                    elem.ord
                FROM public.registrations r
                CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(
                    CASE
                        WHEN pg_catalog.jsonb_typeof(r.team_members) = 'array' THEN r.team_members
                        ELSE '[]'::JSONB
                    END
                ) WITH ORDINALITY AS elem(val, ord)
                WHERE r.participant_id = ac.participant_id
                  AND r.status = 'registered'
                  AND pg_catalog.jsonb_typeof(elem.val) = 'object'
                  AND pg_catalog.jsonb_typeof(elem.val -> 'name') = 'string'
                  AND TRIM(elem.val ->> 'name') <> ''
            ) raw_members
            WHERE NOT EXISTS (
                -- Drop only exact cross-registration repeats identified by name + non-empty phone/email.
                SELECT 1
                FROM (
                    SELECT
                        TRIM(prev_elem.val ->> 'name') AS prev_name,
                        CASE
                            WHEN pg_catalog.jsonb_typeof(prev_elem.val -> 'phone') = 'string'
                                THEN NULLIF(TRIM(prev_elem.val ->> 'phone'), '')
                            ELSE NULL
                        END AS prev_phone,
                        CASE
                            WHEN pg_catalog.jsonb_typeof(prev_elem.val -> 'email') = 'string'
                                THEN NULLIF(LOWER(TRIM(prev_elem.val ->> 'email')), '')
                            ELSE NULL
                        END AS prev_email,
                        pr.registered_at AS prev_reg_at,
                        pr.id AS prev_reg_id
                    FROM public.registrations pr
                    CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(
                        CASE
                            WHEN pg_catalog.jsonb_typeof(pr.team_members) = 'array' THEN pr.team_members
                            ELSE '[]'::JSONB
                        END
                    ) AS prev_elem(val)
                    WHERE pr.participant_id = ac.participant_id
                      AND pr.status = 'registered'
                      AND pr.id <> raw_members.reg_id
                      AND (
                          pr.registered_at < raw_members.registered_at
                          OR (pr.registered_at = raw_members.registered_at AND pr.id < raw_members.reg_id)
                      )
                      AND pg_catalog.jsonb_typeof(prev_elem.val) = 'object'
                      AND pg_catalog.jsonb_typeof(prev_elem.val -> 'name') = 'string'
                ) earlier
                WHERE LOWER(earlier.prev_name) = LOWER(raw_members.member_name)
                  AND (
                      (raw_members.member_phone IS NOT NULL AND earlier.prev_phone = raw_members.member_phone)
                      OR (raw_members.member_email IS NOT NULL AND earlier.prev_email = raw_members.member_email)
                  )
            )
        ) dedup
    ) member_agg ON true
    WHERE ac.id = ANY(p_arrival_checkin_ids)
    ORDER BY ac.checked_in_at ASC, ac.id ASC;
$$;

REVOKE ALL ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_get_arrival_sheets_rows(UUID[]) TO service_role;

COMMIT;
