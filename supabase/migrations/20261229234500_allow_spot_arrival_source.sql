-- ==============================================================================
-- SRISHTI 2.7 — v1.0.9 Hotfix Migration
-- Allow source = 'spot' on public.arrival_checkins for automatic gate check-in
-- after successful Spot Registration.
-- ==============================================================================
-- Preserves all existing data, constraints, triggers, RPCs, and RLS policies.
-- ==============================================================================

BEGIN;

ALTER TABLE public.arrival_checkins
  DROP CONSTRAINT IF EXISTS arrival_checkins_source_check;

ALTER TABLE public.arrival_checkins
  ADD CONSTRAINT arrival_checkins_source_check
  CHECK (source = ANY (ARRAY['qr'::text, 'manual'::text, 'spot'::text]));

COMMIT;

