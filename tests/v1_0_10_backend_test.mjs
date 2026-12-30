import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  APPROVED_UPI_DESTINATIONS,
  EVENT_TEAM_SIZE_LIMITS,
  sanitizeTeamMembers,
  validatePaymentUpiId,
  validateTeamSize,
} from "../supabase/functions/_shared/spot_registration.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");
const MIGRATION_PATH = path.join(
  ROOT,
  "supabase/migrations/20261230220000_v1_0_10_spot_registration_updates.sql",
);
const SPOT_REGISTER_PATH = path.join(
  ROOT,
  "supabase/functions/spot-register/index.ts",
);

test("1. Team-size limits match approved values for all 5 events", () => {
  const cases = [
    { code: "SRI17-TRACE", name: "Tracebot", reject: [0, 6], accept: [1, 2, 3, 4, 5] },
    { code: "SRI27-RELAY", name: "Codex", reject: [1, 3], accept: [2] },
    { code: "SRI27-HUNT", name: "Heist & Seek", reject: [4, 6], accept: [5] },
    { code: "SRI27-QUIZ", name: "Inquizitive", reject: [0, 3], accept: [1, 2] },
    { code: "SRI27-CODE", name: "CodeRush", reject: [1, 3], accept: [2] },
  ];

  for (const tc of cases) {
    const rule = EVENT_TEAM_SIZE_LIMITS[tc.code];
    assert.ok(rule, `Missing rule for ${tc.code}`);
    for (const bad of tc.reject) {
      const res = validateTeamSize({
        totalMembers: bad,
        minTeamSize: rule.min,
        maxTeamSize: rule.max,
        eventName: tc.name,
      });
      assert.equal(res.ok, false, `${tc.name} should reject size ${bad}`);
    }
    for (const good of tc.accept) {
      const res = validateTeamSize({
        totalMembers: good,
        minTeamSize: rule.min,
        maxTeamSize: rule.max,
        eventName: tc.name,
      });
      assert.equal(res.ok, true, `${tc.name} should accept size ${good}`);
    }
  }
});

test("2. Individual member college validation supports mixed colleges and strips checkbox flags", () => {
  const mixed = sanitizeTeamMembers([
    {
      name: "  Alice Thomas ",
      phone: " 9876543210 ",
      college: " St. Thomas College ",
      same_college_as_leader: true,
    },
    {
      name: "Bob Nair",
      phone: "9876543211",
      college: "GEC Thrissur",
      email: " BOB@EXAMPLE.COM ",
      same_college_as_leader: false,
    },
  ]);
  assert.equal(mixed.ok, true);
  assert.deepEqual(mixed.value, [
    { name: "Alice Thomas", phone: "9876543210", college: "St. Thomas College" },
    { name: "Bob Nair", phone: "9876543211", college: "GEC Thrissur", email: "bob@example.com" },
  ]);
  assert.equal("same_college_as_leader" in mixed.value[0], false);

  const sameCollege = sanitizeTeamMembers([
    { name: "Carol", phone: "9876543212", college: "St. Thomas College" },
    { name: "David", phone: "9876543213", college: "St. Thomas College" },
  ]);
  assert.equal(sameCollege.ok, true);
  assert.equal(sameCollege.value.length, 2);

  for (const invalid of [
    [{ name: "Missing", phone: "9876543210" }],
    [{ name: "Empty", phone: "9876543210", college: "" }],
    [{ name: "Spaces", phone: "9876543210", college: "   " }],
    [{ name: "NoPhone", phone: "   ", college: "College A" }],
    [{ name: " ", phone: "9876543210", college: "College A" }],
    ["not-an-object"],
    "not-an-array",
  ]) {
    const res = sanitizeTeamMembers(invalid);
    assert.equal(res.ok, false, `Expected rejection for ${JSON.stringify(invalid)}`);
  }
});

test("3. UPI destination validation allows only approved IDs, supports v1.0.9 null, and blocks cash UPI", () => {
  assert.equal(APPROVED_UPI_DESTINATIONS.length, 3);
  assert.equal(APPROVED_UPI_DESTINATIONS[0].upiId, "abhiramcs2007@okicici");
  assert.equal(APPROVED_UPI_DESTINATIONS[0].isDefault, true);

  for (const id of [
    "abhiramcs2007@okicici",
    "nivedpavery@oksbi",
    "alansaj003@okicici",
    "  NIVEDPAVERY@OKSBI ",
  ]) {
    const res = validatePaymentUpiId("upi", id);
    assert.equal(res.ok, true, `Should approve ${id}`);
    assert.equal(res.value, id.trim().toLowerCase());
  }

  // Legacy v1.0.9 clients omit upi_id
  assert.deepEqual(validatePaymentUpiId("upi", undefined), { ok: true, value: null });
  assert.deepEqual(validatePaymentUpiId("upi", null), { ok: true, value: null });

  // Cash / waived with null/omitted UPI ID
  assert.deepEqual(validatePaymentUpiId("cash", null), { ok: true, value: null });
  assert.deepEqual(validatePaymentUpiId("cash", undefined), { ok: true, value: null });
  assert.deepEqual(validatePaymentUpiId("waived", null), { ok: true, value: null });

  // Reject unapproved UPI IDs and cash/waived with UPI ID
  assert.equal(validatePaymentUpiId("upi", "attacker@okaxis").ok, false);
  assert.equal(validatePaymentUpiId("cash", "abhiramcs2007@okicici").ok, false);
  assert.equal(validatePaymentUpiId("waived", "abhiramcs2007@okicici").ok, false);
  assert.equal(validatePaymentUpiId("upi", 12345).ok, false);
});

test("4. Migration SQL enforces verified live event mapping, end_time=NULL, security, and preserves v1.0.9", () => {
  const sql = fs.readFileSync(MIGRATION_PATH, "utf8");

  // Authoritative live event mapping
  assert.match(sql, /coordinators = 'Abhiram & Akash'[\s\S]*?WHERE event_code = 'SRI17-TRACE'/);
  assert.match(sql, /coordinators = 'Anna & Meera'[\s\S]*?start_time = TIME '09:00:00'[\s\S]*?end_time = NULL[\s\S]*?venue = '1st Year Class and CS Lab'[\s\S]*?min_team_size = 2[\s\S]*?max_team_size = 2[\s\S]*?WHERE event_code = 'SRI27-CODE'/);
  assert.match(sql, /coordinators = 'Gift & Nandana'[\s\S]*?start_time = TIME '09:00:00'[\s\S]*?end_time = NULL[\s\S]*?venue = 'Medlycott Hall'[\s\S]*?min_team_size = 5[\s\S]*?max_team_size = 5[\s\S]*?WHERE event_code = 'SRI27-HUNT'/);
  assert.match(sql, /coordinators = 'Sreyesh & Vandana'[\s\S]*?start_time = TIME '09:45:00'[\s\S]*?end_time = NULL[\s\S]*?venue = '2nd & 3rd Year Class, Menachery Hall'[\s\S]*?registration_type = 'both'[\s\S]*?min_team_size = 1[\s\S]*?max_team_size = 2[\s\S]*?WHERE event_code = 'SRI27-QUIZ'/);
  assert.match(sql, /coordinators = 'Haifa & Krishna'[\s\S]*?start_time = TIME '13:30:00'[\s\S]*?end_time = NULL[\s\S]*?venue = 'CS Lab \(UG\)'[\s\S]*?min_team_size = 2[\s\S]*?max_team_size = 2[\s\S]*?WHERE event_code = 'SRI27-RELAY'/);

  // Merchandise untouched (no WHERE clause targeting merch codes)
  assert.doesNotMatch(sql, /WHERE\s+event_code\s*=\s*'SRI27-PLUSH'/i);
  assert.doesNotMatch(sql, /WHERE\s+event_code\s*=\s*'SRI27-TEE'/i);

  // No ambiguous overload: drops 12-arg, creates 13-arg with DEFAULT NULL
  assert.match(sql, /DROP FUNCTION IF EXISTS public\.fn_create_spot_registration/);
  assert.match(sql, /p_payment_upi_id TEXT DEFAULT NULL/);

  // Security & v1.0.9 preservation
  assert.match(sql, /SECURITY DEFINER/);
  assert.match(sql, /SET search_path = public, pg_temp/);
  assert.match(sql, /REVOKE ALL ON FUNCTION public\.fn_create_spot_registration[\s\S]*?FROM PUBLIC, anon, authenticated/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION public\.fn_create_spot_registration[\s\S]*?TO service_role/);
  assert.match(sql, /INSERT INTO public\.arrival_checkins/);
  assert.match(sql, /INSERT INTO public\.spot_registration_emails/);
  assert.equal(sql.includes("INSERT INTO public.event_attendance"), false);
  assert.equal(sql.includes("UPDATE public.volunteers"), false);
  assert.equal(sql.includes("auth.users"), false);
});

test("5. spot-register Edge Function wires v1.0.10 validation and passes p_payment_upi_id", () => {
  const src = fs.readFileSync(SPOT_REGISTER_PATH, "utf8");
  assert.match(src, /sanitizeTeamMembers/);
  assert.match(src, /validatePaymentUpiId/);
  assert.match(src, /p_payment_upi_id:\s*validatedUpi\.value/);
  assert.match(src, /p_payment_reference:/);
  assert.match(src, /dispatchSpotConfirmationEmail/);
});
