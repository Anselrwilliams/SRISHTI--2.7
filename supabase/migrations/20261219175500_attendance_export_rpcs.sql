-- ==============================================================================
-- SRISHTI 2.7 Migration: Materialized Participant Attendance Export Snapshots
-- Target Project: sdkadflrxjdhxduwvrsz
-- ==============================================================================
-- Materialized export snapshots with keyset (row_ordinal) pagination:
--   - public.attendance_export_snapshots (snapshot header, owner, expiry)
--   - public.attendance_export_snapshot_rows (immutable materialized rows)
--   - public.fn_create_export_snapshot(p_export_type, p_event_id)
--   - public.fn_export_arrival_checkins(p_snapshot_id, p_limit, p_last_ordinal)
--   - public.fn_export_event_attendance(p_snapshot_id, p_limit, p_last_ordinal)
-- ==============================================================================

BEGIN;

-- Drop prior function signatures if present
DROP FUNCTION IF EXISTS public.fn_get_export_snapshot();
DROP FUNCTION IF EXISTS public.fn_create_export_snapshot(text, uuid);
DROP FUNCTION IF EXISTS public.fn_export_arrival_checkins(integer, integer);
DROP FUNCTION IF EXISTS public.fn_export_arrival_checkins(integer, integer, timestamptz);
DROP FUNCTION IF EXISTS public.fn_export_arrival_checkins(uuid, integer, integer);
DROP FUNCTION IF EXISTS public.fn_export_event_attendance(uuid, integer, integer);
DROP FUNCTION IF EXISTS public.fn_export_event_attendance(uuid, integer, integer, timestamptz);

-- ------------------------------------------------------------------------------
-- 1. Materialized Snapshot Storage (Locked Down — RPC Access Only)
-- ------------------------------------------------------------------------------
-- Note: volunteer_id and event_id intentionally have NO foreign key constraints
-- so materialized snapshots survive deletion of source volunteer/event records.
CREATE TABLE IF NOT EXISTS public.attendance_export_snapshots (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  owner_auth_uid uuid NOT NULL,
  volunteer_id uuid NOT NULL,
  export_type text NOT NULL CHECK (export_type IN ('arrivals', 'event_attendance')),
  event_id uuid,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  expires_at timestamptz NOT NULL DEFAULT (pg_catalog.clock_timestamp() + interval '15 minutes')
);

-- Existing-table compatibility: ensure required columns/defaults exist and
-- drop any prior FK constraints referencing public.volunteers or public.events.
ALTER TABLE public.attendance_export_snapshots
  ADD COLUMN IF NOT EXISTS owner_auth_uid uuid,
  ADD COLUMN IF NOT EXISTS volunteer_id uuid,
  ADD COLUMN IF NOT EXISTS export_type text,
  ADD COLUMN IF NOT EXISTS event_id uuid,
  ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT pg_catalog.clock_timestamp(),
  ADD COLUMN IF NOT EXISTS expires_at timestamptz DEFAULT (pg_catalog.clock_timestamp() + interval '15 minutes');

ALTER TABLE public.attendance_export_snapshots
  ALTER COLUMN created_at SET DEFAULT pg_catalog.clock_timestamp(),
  ALTER COLUMN expires_at SET DEFAULT (pg_catalog.clock_timestamp() + interval '15 minutes');

-- Narrow existing-table FK cleanup: drop ONLY single-column FKs on
-- attendance_export_snapshots that constrain volunteer_id -> public.volunteers(id)
-- or event_id -> public.events(id).
DO $$
DECLARE
  v_con RECORD;
BEGIN
  FOR v_con IN
    SELECT c.conname
    FROM pg_catalog.pg_constraint c
    JOIN pg_catalog.pg_attribute a
      ON a.attrelid = c.conrelid
     AND a.attnum = c.conkey[1]
     AND NOT a.attisdropped
    JOIN pg_catalog.pg_attribute ra
      ON ra.attrelid = c.confrelid
     AND ra.attnum = c.confkey[1]
     AND NOT ra.attisdropped
    WHERE c.conrelid = 'public.attendance_export_snapshots'::regclass
      AND c.contype = 'f'
      AND pg_catalog.array_length(c.conkey, 1) = 1
      AND pg_catalog.array_length(c.confkey, 1) = 1
      AND (
        (c.confrelid = 'public.volunteers'::regclass AND a.attname = 'volunteer_id' AND ra.attname = 'id')
        OR
        (c.confrelid = 'public.events'::regclass AND a.attname = 'event_id' AND ra.attname = 'id')
      )
  LOOP
    EXECUTE pg_catalog.format(
      'ALTER TABLE public.attendance_export_snapshots DROP CONSTRAINT IF EXISTS %I',
      v_con.conname
    );
  END LOOP;
END;
$$;

CREATE INDEX IF NOT EXISTS idx_attendance_export_snapshots_expires_at
  ON public.attendance_export_snapshots (expires_at);

CREATE INDEX IF NOT EXISTS idx_attendance_export_snapshots_owner
  ON public.attendance_export_snapshots (owner_auth_uid, created_at DESC);

CREATE TABLE IF NOT EXISTS public.attendance_export_snapshot_rows (
  snapshot_id uuid NOT NULL REFERENCES public.attendance_export_snapshots(id) ON DELETE CASCADE,
  row_ordinal integer NOT NULL CHECK (row_ordinal >= 1),
  row_data jsonb NOT NULL,
  PRIMARY KEY (snapshot_id, row_ordinal)
);

-- Explicit schema & constraint validation for both snapshot tables.
-- Fails loudly if pre-existing tables have incompatible columns, types,
-- nullability, defaults, keys, or constraints.
DO $$
DECLARE
  v_snap_oid oid := 'public.attendance_export_snapshots'::regclass;
  v_rows_oid oid := 'public.attendance_export_snapshot_rows'::regclass;
  v_col RECORD;
  v_pk_cols text[];
  v_def text;
  v_req RECORD;
BEGIN
  -- 1. Validate attendance_export_snapshots columns, types, and NOT NULL
  FOR v_req IN
    SELECT * FROM (VALUES
      ('id', 'uuid', true),
      ('owner_auth_uid', 'uuid', true),
      ('volunteer_id', 'uuid', true),
      ('export_type', 'text', true),
      ('event_id', 'uuid', false),
      ('created_at', 'timestamp with time zone', true),
      ('expires_at', 'timestamp with time zone', true)
    ) AS t(col_name, expected_type, expected_not_null)
  LOOP
    SELECT
      pg_catalog.format_type(a.atttypid, a.atttypmod) AS actual_type,
      a.attnotnull AS actual_not_null,
      pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS actual_default
    INTO v_col
    FROM pg_catalog.pg_attribute a
    LEFT JOIN pg_catalog.pg_attrdef d
      ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = v_snap_oid
      AND a.attname = v_req.col_name
      AND a.attnum > 0
      AND NOT a.attisdropped;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Missing column public.attendance_export_snapshots.%', v_req.col_name;
    END IF;
    IF v_col.actual_type <> v_req.expected_type THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Column public.attendance_export_snapshots.% has type %, expected %',
        v_req.col_name, v_col.actual_type, v_req.expected_type;
    END IF;
    IF v_col.actual_not_null IS DISTINCT FROM v_req.expected_not_null THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Column public.attendance_export_snapshots.% NOT NULL mismatch (actual=%, expected=%)',
        v_req.col_name, v_col.actual_not_null, v_req.expected_not_null;
    END IF;
    IF v_req.col_name = 'id' AND pg_catalog.regexp_replace(pg_catalog.lower(COALESCE(v_col.actual_default, '')), '\s+', ' ', 'g') !~ '^(pg_catalog\.)?gen_random_uuid\(\)$' THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: public.attendance_export_snapshots.id default (%) must be gen_random_uuid()', v_col.actual_default;
    END IF;
    IF v_req.col_name = 'created_at' AND pg_catalog.regexp_replace(pg_catalog.lower(COALESCE(v_col.actual_default, '')), '\s+', ' ', 'g') !~ '^(pg_catalog\.)?clock_timestamp\(\)$' THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: public.attendance_export_snapshots.created_at default (%) must be clock_timestamp()', v_col.actual_default;
    END IF;
    IF v_req.col_name = 'expires_at' AND pg_catalog.regexp_replace(pg_catalog.lower(COALESCE(v_col.actual_default, '')), '\s+', ' ', 'g') !~ '^\(?(pg_catalog\.)?clock_timestamp\(\) \+ (''00:15:00''::interval|interval ''15 minutes'')\)?$' THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: public.attendance_export_snapshots.expires_at default (%) must be clock_timestamp() + interval ''15 minutes''', v_col.actual_default;
    END IF;
  END LOOP;

  -- 2. Validate attendance_export_snapshots primary key (id)
  SELECT pg_catalog.array_agg(a.attname ORDER BY k.ord)
  INTO v_pk_cols
  FROM pg_catalog.pg_constraint c
  CROSS JOIN LATERAL pg_catalog.unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
  JOIN pg_catalog.pg_attribute a
    ON a.attrelid = c.conrelid AND a.attnum = k.attnum
  WHERE c.conrelid = v_snap_oid AND c.contype = 'p';

  IF v_pk_cols IS DISTINCT FROM ARRAY['id']::text[] THEN
    RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: public.attendance_export_snapshots PK must be (id), found %', v_pk_cols;
  END IF;

  -- 3. Validate export_type CHECK constraint (validated, exact allowed values only)
  SELECT pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.pg_get_constraintdef(c.oid, true)), '\s+', ' ', 'g')
  INTO v_def
  FROM pg_catalog.pg_constraint c
  JOIN pg_catalog.pg_attribute a
    ON a.attrelid = c.conrelid
   AND a.attnum = c.conkey[1]
   AND NOT a.attisdropped
  WHERE c.conrelid = v_snap_oid
    AND c.contype = 'c'
    AND c.convalidated = true
    AND pg_catalog.array_length(c.conkey, 1) = 1
    AND a.attname = 'export_type'
    AND (
      pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.pg_get_constraintdef(c.oid, true)), '\s+', ' ', 'g') ~ '^check \(\(?export_type = any \(array\[''arrivals''(::text)?, ''event_attendance''(::text)?\]\)\)?\)$'
      OR
      pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.pg_get_constraintdef(c.oid, true)), '\s+', ' ', 'g') ~ '^check \(\(?export_type = ''arrivals''(::text)? or export_type = ''event_attendance''(::text)?\)?\)$'
    )
  LIMIT 1;

  IF v_def IS NULL THEN
    RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Missing validated export_type CHECK constraint for (arrivals, event_attendance) on public.attendance_export_snapshots';
  END IF;

  -- 4. Validate attendance_export_snapshot_rows columns, types, and NOT NULL
  FOR v_req IN
    SELECT * FROM (VALUES
      ('snapshot_id', 'uuid', true),
      ('row_ordinal', 'integer', true),
      ('row_data', 'jsonb', true)
    ) AS t(col_name, expected_type, expected_not_null)
  LOOP
    SELECT
      pg_catalog.format_type(a.atttypid, a.atttypmod) AS actual_type,
      a.attnotnull AS actual_not_null
    INTO v_col
    FROM pg_catalog.pg_attribute a
    WHERE a.attrelid = v_rows_oid
      AND a.attname = v_req.col_name
      AND a.attnum > 0
      AND NOT a.attisdropped;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Missing column public.attendance_export_snapshot_rows.%', v_req.col_name;
    END IF;
    IF v_col.actual_type <> v_req.expected_type THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Column public.attendance_export_snapshot_rows.% has type %, expected %',
        v_req.col_name, v_col.actual_type, v_req.expected_type;
    END IF;
    IF v_col.actual_not_null IS DISTINCT FROM v_req.expected_not_null THEN
      RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Column public.attendance_export_snapshot_rows.% NOT NULL must be %',
        v_req.col_name, v_req.expected_not_null;
    END IF;
  END LOOP;

  -- 5. Validate composite PK (snapshot_id, row_ordinal)
  SELECT pg_catalog.array_agg(a.attname ORDER BY k.ord)
  INTO v_pk_cols
  FROM pg_catalog.pg_constraint c
  CROSS JOIN LATERAL pg_catalog.unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
  JOIN pg_catalog.pg_attribute a
    ON a.attrelid = c.conrelid AND a.attnum = k.attnum
  WHERE c.conrelid = v_rows_oid AND c.contype = 'p';

  IF v_pk_cols IS DISTINCT FROM ARRAY['snapshot_id', 'row_ordinal']::text[] THEN
    RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: public.attendance_export_snapshot_rows PK must be (snapshot_id, row_ordinal), found %', v_pk_cols;
  END IF;

  -- 6. Validate row_ordinal >= 1 CHECK constraint (validated, exact semantics)
  SELECT pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.pg_get_constraintdef(c.oid, true)), '\s+', ' ', 'g')
  INTO v_def
  FROM pg_catalog.pg_constraint c
  JOIN pg_catalog.pg_attribute a
    ON a.attrelid = c.conrelid
   AND a.attnum = c.conkey[1]
   AND NOT a.attisdropped
  WHERE c.conrelid = v_rows_oid
    AND c.contype = 'c'
    AND c.convalidated = true
    AND pg_catalog.array_length(c.conkey, 1) = 1
    AND a.attname = 'row_ordinal'
    AND pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.pg_get_constraintdef(c.oid, true)), '\s+', ' ', 'g') ~ '^check \(\(?row_ordinal >= 1\)?\)$'
  LIMIT 1;

  IF v_def IS NULL THEN
    RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Missing validated row_ordinal >= 1 CHECK constraint on public.attendance_export_snapshot_rows';
  END IF;

  -- 7. Validate FK snapshot_id -> attendance_export_snapshots(id) ON DELETE CASCADE (validated)
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint c
    JOIN pg_catalog.pg_attribute a
      ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1] AND NOT a.attisdropped
    JOIN pg_catalog.pg_attribute ra
      ON ra.attrelid = c.confrelid AND ra.attnum = c.confkey[1] AND NOT ra.attisdropped
    WHERE c.conrelid = v_rows_oid
      AND c.contype = 'f'
      AND c.convalidated = true
      AND c.confrelid = v_snap_oid
      AND c.confdeltype = 'c'
      AND pg_catalog.array_length(c.conkey, 1) = 1
      AND pg_catalog.array_length(c.confkey, 1) = 1
      AND a.attname = 'snapshot_id'
      AND ra.attname = 'id'
  ) THEN
    RAISE EXCEPTION 'SCHEMA_VALIDATION_FAILED: Missing validated ON DELETE CASCADE FK from public.attendance_export_snapshot_rows(snapshot_id) to public.attendance_export_snapshots(id)';
  END IF;
END;
$$;

ALTER TABLE public.attendance_export_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_export_snapshot_rows ENABLE ROW LEVEL SECURITY;

-- Zero direct client access (no RLS policies for anon/authenticated)
REVOKE ALL ON TABLE public.attendance_export_snapshots FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.attendance_export_snapshot_rows FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------------------------
-- 2. Create Materialized Export Snapshot
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_create_export_snapshot(
  p_export_type text,
  p_event_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_auth_uid uuid;
  v_caller RECORD;
  v_role text;
  v_export_type text;
  v_snapshot_id uuid;
  v_active_count integer;
  v_max_active_snapshots CONSTANT integer := 5;
BEGIN
  v_auth_uid := auth.uid();
  IF v_auth_uid IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Authentication required' USING ERRCODE = '28000';
  END IF;

  SELECT v.id, v.role, v.status
  INTO v_caller
  FROM public.volunteers v
  WHERE v.auth_user_id = v_auth_uid;

  IF v_caller.id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Volunteer profile not found' USING ERRCODE = '28000';
  END IF;

  IF v_caller.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FORBIDDEN: Volunteer account is inactive' USING ERRCODE = '28001';
  END IF;

  v_role := COALESCE(pg_catalog.lower(v_caller.role), '');
  v_export_type := COALESCE(pg_catalog.lower(pg_catalog.btrim(p_export_type)), '');

  IF v_export_type NOT IN ('arrivals', 'event_attendance') THEN
    RAISE EXCEPTION 'INVALID_EXPORT_TYPE: Supported types are arrivals and event_attendance'
      USING ERRCODE = '22023';
  END IF;

  IF v_export_type = 'arrivals' THEN
    IF v_role NOT IN ('registration', 'admin') THEN
      RAISE EXCEPTION 'FORBIDDEN: Only registration coordinators and admins can export fest arrivals'
        USING ERRCODE = '28002';
    END IF;
    IF p_event_id IS NOT NULL THEN
      RAISE EXCEPTION 'INVALID_PARAMETER: event_id is not applicable to arrivals export'
        USING ERRCODE = '22023';
    END IF;
  ELSE
    IF v_role NOT IN ('event_staff', 'admin') THEN
      RAISE EXCEPTION 'FORBIDDEN: Only event coordinators and admins can export event attendance'
        USING ERRCODE = '28002';
    END IF;
    IF v_role = 'event_staff' THEN
      IF p_event_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_PARAMETER: event_id is required for event staff exports'
          USING ERRCODE = '22023';
      END IF;
      IF NOT EXISTS (
        SELECT 1
        FROM public.event_staff es
        WHERE es.volunteer_id = v_caller.id
          AND es.event_id = p_event_id
      ) THEN
        RAISE EXCEPTION 'FORBIDDEN: Coordinator is not assigned to the requested event'
          USING ERRCODE = '28003';
      END IF;
    END IF;
  END IF;

  -- Serialize concurrent snapshot creation per volunteer without blocking other users
  PERFORM pg_catalog.pg_advisory_xact_lock(19427, pg_catalog.hashtext(v_caller.id::text));

  -- Concurrency-safe bounded cleanup of expired snapshots (never touches active ones)
  DELETE FROM public.attendance_export_snapshots s
  WHERE s.id IN (
    SELECT old.id
    FROM public.attendance_export_snapshots old
    WHERE old.expires_at <= pg_catalog.clock_timestamp()
    ORDER BY old.expires_at ASC
    LIMIT 50
    FOR UPDATE SKIP LOCKED
  );

  -- Enforce per-user active (unexpired) snapshot limit
  SELECT pg_catalog.count(*)::integer
  INTO v_active_count
  FROM public.attendance_export_snapshots s
  WHERE s.volunteer_id = v_caller.id
    AND s.expires_at > pg_catalog.clock_timestamp();

  IF v_active_count >= v_max_active_snapshots THEN
    RAISE EXCEPTION 'SNAPSHOT_LIMIT_EXCEEDED: Maximum of % active export snapshots reached. Please wait for existing exports to expire.', v_max_active_snapshots
      USING ERRCODE = '53000';
  END IF;

  INSERT INTO public.attendance_export_snapshots (
    owner_auth_uid,
    volunteer_id,
    export_type,
    event_id,
    created_at,
    expires_at
  )
  VALUES (
    v_auth_uid,
    v_caller.id,
    v_export_type,
    p_event_id,
    pg_catalog.clock_timestamp(),
    pg_catalog.clock_timestamp() + interval '15 minutes'
  )
  RETURNING id INTO v_snapshot_id;

  IF v_export_type = 'arrivals' THEN
    INSERT INTO public.attendance_export_snapshot_rows (snapshot_id, row_ordinal, row_data)
    SELECT
      v_snapshot_id,
      pg_catalog.row_number() OVER (
        ORDER BY ac.checked_in_at DESC, p.participant_code ASC, ac.participant_id ASC
      )::integer AS row_ordinal,
      pg_catalog.jsonb_build_object(
        'participant_id', ac.participant_id,
        'participant_code', p.participant_code,
        'participant_name', p.name,
        'email', p.email,
        'phone', p.phone,
        'college', p.college,
        'department', p.department,
        'year', p.year,
        'checkin_status', 'Checked In',
        'checked_in_at', ac.checked_in_at,
        'checkin_source', ac.source,
        'registered_events', COALESCE(reg_summary.registered_events, '')
      ) AS row_data
    FROM public.arrival_checkins ac
    JOIN public.participants p
      ON p.id = ac.participant_id
    LEFT JOIN LATERAL (
      SELECT pg_catalog.string_agg(DISTINCT e.event_code, ', ' ORDER BY e.event_code) AS registered_events
      FROM public.registrations r
      JOIN public.events e ON e.id = r.event_id
      WHERE r.participant_id = ac.participant_id
        AND r.status = 'registered'
    ) reg_summary ON true;
  ELSE
    INSERT INTO public.attendance_export_snapshot_rows (snapshot_id, row_ordinal, row_data)
    SELECT
      v_snapshot_id,
      pg_catalog.row_number() OVER (
        ORDER BY ea.marked_at DESC, p.participant_code ASC, ea.participant_id ASC, ea.event_id ASC
      )::integer AS row_ordinal,
      pg_catalog.jsonb_build_object(
        'participant_id', ea.participant_id,
        'event_id', ea.event_id,
        'participant_code', p.participant_code,
        'participant_name', p.name,
        'email', p.email,
        'phone', p.phone,
        'college', p.college,
        'department', p.department,
        'year', p.year,
        'event_code', e.event_code,
        'event_name', e.name,
        'checkin_status', 'Checked In',
        'checked_in_at', ea.marked_at,
        'checkin_source', ea.source,
        'registration_type', COALESCE(e.registration_type, 'individual'),
        'team_members', COALESCE(r.team_members, '[]'::jsonb)
      ) AS row_data
    FROM public.event_attendance ea
    JOIN public.participants p
      ON p.id = ea.participant_id
    JOIN public.events e
      ON e.id = ea.event_id
    LEFT JOIN public.registrations r
      ON r.participant_id = ea.participant_id
     AND r.event_id = ea.event_id
    WHERE (
        v_role = 'admin'
        OR (
          p_event_id IS NOT NULL
          AND ea.event_id = p_event_id
          AND EXISTS (
            SELECT 1
            FROM public.event_staff es
            WHERE es.volunteer_id = v_caller.id
              AND es.event_id = ea.event_id
          )
        )
      )
      AND (p_event_id IS NULL OR ea.event_id = p_event_id);
  END IF;

  RETURN v_snapshot_id;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_create_export_snapshot(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_create_export_snapshot(text, uuid) TO authenticated;

-- ------------------------------------------------------------------------------
-- 3. Retrieve Materialized Arrival Check-in Pages (Keyset by row_ordinal)
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_export_arrival_checkins(
  p_snapshot_id uuid,
  p_limit integer DEFAULT 500,
  p_last_ordinal integer DEFAULT 0
)
RETURNS TABLE (
  row_ordinal integer,
  participant_id uuid,
  participant_code text,
  participant_name text,
  email text,
  phone text,
  college text,
  department text,
  year text,
  checkin_status text,
  checked_in_at timestamptz,
  checkin_source text,
  registered_events text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_auth_uid uuid;
  v_caller RECORD;
  v_role text;
  v_snapshot RECORD;
  v_limit integer;
  v_last_ordinal integer;
BEGIN
  v_auth_uid := auth.uid();
  IF v_auth_uid IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Authentication required' USING ERRCODE = '28000';
  END IF;

  SELECT v.id, v.role, v.status
  INTO v_caller
  FROM public.volunteers v
  WHERE v.auth_user_id = v_auth_uid;

  IF v_caller.id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Volunteer profile not found' USING ERRCODE = '28000';
  END IF;

  IF v_caller.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FORBIDDEN: Volunteer account is inactive' USING ERRCODE = '28001';
  END IF;

  v_role := COALESCE(pg_catalog.lower(v_caller.role), '');
  IF v_role NOT IN ('registration', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Only registration coordinators and admins can export fest arrivals'
      USING ERRCODE = '28002';
  END IF;

  SELECT s.id, s.owner_auth_uid, s.volunteer_id, s.export_type, s.expires_at
  INTO v_snapshot
  FROM public.attendance_export_snapshots s
  WHERE s.id = p_snapshot_id;

  IF v_snapshot.id IS NULL
     OR v_snapshot.owner_auth_uid IS DISTINCT FROM v_auth_uid
     OR v_snapshot.volunteer_id IS DISTINCT FROM v_caller.id
     OR v_snapshot.export_type <> 'arrivals' THEN
    RAISE EXCEPTION 'FORBIDDEN: Snapshot not found or access denied' USING ERRCODE = '28003';
  END IF;

  IF v_snapshot.expires_at <= pg_catalog.statement_timestamp() THEN
    RAISE EXCEPTION 'SNAPSHOT_EXPIRED: Export snapshot has expired. Please start a new export.'
      USING ERRCODE = 'P0001';
  END IF;

  v_limit := LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000);
  v_last_ordinal := GREATEST(COALESCE(p_last_ordinal, 0), 0);

  RETURN QUERY
  SELECT
    r.row_ordinal,
    (r.row_data->>'participant_id')::uuid,
    r.row_data->>'participant_code',
    r.row_data->>'participant_name',
    r.row_data->>'email',
    r.row_data->>'phone',
    r.row_data->>'college',
    r.row_data->>'department',
    r.row_data->>'year',
    r.row_data->>'checkin_status',
    (r.row_data->>'checked_in_at')::timestamptz,
    r.row_data->>'checkin_source',
    r.row_data->>'registered_events'
  FROM public.attendance_export_snapshot_rows r
  WHERE r.snapshot_id = p_snapshot_id
    AND r.row_ordinal > v_last_ordinal
  ORDER BY r.row_ordinal ASC
  LIMIT v_limit;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_export_arrival_checkins(uuid, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_export_arrival_checkins(uuid, integer, integer) TO authenticated;

-- ------------------------------------------------------------------------------
-- 4. Retrieve Materialized Event Attendance Pages (Keyset by row_ordinal)
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_export_event_attendance(
  p_snapshot_id uuid,
  p_limit integer DEFAULT 500,
  p_last_ordinal integer DEFAULT 0
)
RETURNS TABLE (
  row_ordinal integer,
  participant_id uuid,
  event_id uuid,
  participant_code text,
  participant_name text,
  email text,
  phone text,
  college text,
  department text,
  year text,
  event_code text,
  event_name text,
  checkin_status text,
  checked_in_at timestamptz,
  checkin_source text,
  registration_type text,
  team_members jsonb
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_auth_uid uuid;
  v_caller RECORD;
  v_role text;
  v_snapshot RECORD;
  v_limit integer;
  v_last_ordinal integer;
BEGIN
  v_auth_uid := auth.uid();
  IF v_auth_uid IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Authentication required' USING ERRCODE = '28000';
  END IF;

  SELECT v.id, v.role, v.status
  INTO v_caller
  FROM public.volunteers v
  WHERE v.auth_user_id = v_auth_uid;

  IF v_caller.id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Volunteer profile not found' USING ERRCODE = '28000';
  END IF;

  IF v_caller.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FORBIDDEN: Volunteer account is inactive' USING ERRCODE = '28001';
  END IF;

  v_role := COALESCE(pg_catalog.lower(v_caller.role), '');
  IF v_role NOT IN ('event_staff', 'admin') THEN
    RAISE EXCEPTION 'FORBIDDEN: Only event coordinators and admins can export event attendance'
      USING ERRCODE = '28002';
  END IF;

  SELECT s.id, s.owner_auth_uid, s.volunteer_id, s.export_type, s.event_id, s.expires_at
  INTO v_snapshot
  FROM public.attendance_export_snapshots s
  WHERE s.id = p_snapshot_id;

  IF v_snapshot.id IS NULL
     OR v_snapshot.owner_auth_uid IS DISTINCT FROM v_auth_uid
     OR v_snapshot.volunteer_id IS DISTINCT FROM v_caller.id
     OR v_snapshot.export_type <> 'event_attendance' THEN
    RAISE EXCEPTION 'FORBIDDEN: Snapshot not found or access denied' USING ERRCODE = '28003';
  END IF;

  IF v_snapshot.expires_at <= pg_catalog.statement_timestamp() THEN
    RAISE EXCEPTION 'SNAPSHOT_EXPIRED: Export snapshot has expired. Please start a new export.'
      USING ERRCODE = 'P0001';
  END IF;

  IF v_role = 'event_staff' THEN
    IF v_snapshot.event_id IS NULL OR NOT EXISTS (
      SELECT 1
      FROM public.event_staff es
      WHERE es.volunteer_id = v_caller.id
        AND es.event_id = v_snapshot.event_id
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: Coordinator is not assigned to the requested event'
        USING ERRCODE = '28003';
    END IF;
  END IF;

  v_limit := LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000);
  v_last_ordinal := GREATEST(COALESCE(p_last_ordinal, 0), 0);

  RETURN QUERY
  SELECT
    r.row_ordinal,
    (r.row_data->>'participant_id')::uuid,
    (r.row_data->>'event_id')::uuid,
    r.row_data->>'participant_code',
    r.row_data->>'participant_name',
    r.row_data->>'email',
    r.row_data->>'phone',
    r.row_data->>'college',
    r.row_data->>'department',
    r.row_data->>'year',
    r.row_data->>'event_code',
    r.row_data->>'event_name',
    r.row_data->>'checkin_status',
    (r.row_data->>'checked_in_at')::timestamptz,
    r.row_data->>'checkin_source',
    r.row_data->>'registration_type',
    COALESCE(r.row_data->'team_members', '[]'::jsonb)
  FROM public.attendance_export_snapshot_rows r
  WHERE r.snapshot_id = p_snapshot_id
    AND r.row_ordinal > v_last_ordinal
  ORDER BY r.row_ordinal ASC
  LIMIT v_limit;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_export_event_attendance(uuid, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_export_event_attendance(uuid, integer, integer) TO authenticated;

COMMIT;
