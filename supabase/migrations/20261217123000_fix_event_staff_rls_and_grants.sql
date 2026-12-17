-- ==============================================================================
-- SRISHTI 2.7 Migration: Restore Event Staff Assignment Visibility (RLS & Grants)
-- Target Project: sdkadflrxjdhxduwvrsz
-- ==============================================================================
-- Root Cause:
--   20261005140023_admin_only_rls_remediation.sql enabled RLS on public.event_staff
--   and dropped "Public access for event_staff" without adding replacement
--   policies for authenticated event_staff or admin users.
--
-- Security Design:
--   - Anonymous users (anon) remain completely blocked.
--   - Authenticated event_staff coordinators can SELECT only their own active
--     assignment rows (matched via volunteers.auth_user_id = auth.uid()).
--   - Authenticated admins (public.is_srishti_admin()) can SELECT, INSERT, and
--     DELETE event_staff assignments for Admin Dashboard management.
--   - Non-admin authenticated users cannot INSERT, UPDATE, or DELETE rows.
-- ==============================================================================

BEGIN;

-- 1. Ensure RLS remains enabled on public.event_staff
ALTER TABLE public.event_staff ENABLE ROW LEVEL SECURITY;

-- 2. Harden table-level privileges (separate from RLS policies)
REVOKE ALL ON TABLE public.event_staff FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.event_staff TO authenticated;
GRANT ALL ON TABLE public.event_staff TO service_role;

-- 3. Remove any legacy permissive or duplicate policies
DROP POLICY IF EXISTS "Public access for event_staff" ON public.event_staff;
DROP POLICY IF EXISTS "Event staff can view own assignments" ON public.event_staff;
DROP POLICY IF EXISTS "Admins can manage event_staff" ON public.event_staff;

-- 4. Narrow SELECT policy: active volunteers/staff can read only their own assignments
CREATE POLICY "Event staff can view own assignments"
  ON public.event_staff
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.volunteers v
      WHERE v.id = event_staff.volunteer_id
        AND v.auth_user_id = auth.uid()
        AND v.status = 'active'
    )
  );

-- 5. Admin management policy: only active admins can view/assign/remove event_staff
CREATE POLICY "Admins can manage event_staff"
  ON public.event_staff
  FOR ALL
  TO authenticated
  USING (public.is_srishti_admin())
  WITH CHECK (public.is_srishti_admin());

COMMIT;
