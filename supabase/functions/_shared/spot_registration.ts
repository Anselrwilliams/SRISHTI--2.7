/**
 * SRISHTI 2.7 — v1.0.10 Pure Spot Registration Validation Helpers
 * Shared by supabase/functions/spot-register/index.ts and Node unit tests.
 */

export const APPROVED_UPI_DESTINATIONS = [
  { payeeName: "Abhiram C S", upiId: "abhiramcs2007@okicici", isDefault: true },
  { payeeName: "Nived K P", upiId: "nivedpavery@oksbi", isDefault: false },
  { payeeName: "Alan Saj", upiId: "alansaj003@okicici", isDefault: false },
] as const;

export const APPROVED_UPI_ID_SET: ReadonlySet<string> = new Set(
  APPROVED_UPI_DESTINATIONS.map((entry) => entry.upiId),
);

export const EVENT_TEAM_SIZE_LIMITS: Readonly<
  Record<string, { min: number; max: number; registrationType: "both" | "team" }>
> = {
  "SRI17-TRACE": { min: 1, max: 5, registrationType: "both" },
  "SRI27-CODE": { min: 2, max: 2, registrationType: "team" },
  "SRI27-HUNT": { min: 5, max: 5, registrationType: "team" },
  "SRI27-QUIZ": { min: 1, max: 2, registrationType: "both" },
  "SRI27-RELAY": { min: 2, max: 2, registrationType: "team" },
};

export interface SanitizedTeamMember {
  name: string;
  phone: string;
  college: string;
  email?: string;
  year?: string;
  roll?: string;
}

export type ValidationResult<T> =
  | { ok: true; value: T }
  | { ok: false; error: string };

/**
 * Validates and normalizes `team_members` JSON payload.
 * - Requires name, phone, and college for every additional member.
 * - Strips UI-only checkbox fields (such as `same_college_as_leader`).
 */
export function sanitizeTeamMembers(
  rawMembers: unknown,
): ValidationResult<SanitizedTeamMember[]> {
  if (rawMembers === undefined || rawMembers === null) {
    return { ok: true, value: [] };
  }
  if (!Array.isArray(rawMembers)) {
    return { ok: false, error: "team_members must be an array" };
  }

  const sanitized: SanitizedTeamMember[] = [];
  for (let i = 0; i < rawMembers.length; i++) {
    const entry = rawMembers[i];
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      return { ok: false, error: `Team member ${i + 2} must be an object` };
    }
    const obj = entry as Record<string, unknown>;
    const name = typeof obj.name === "string" ? obj.name.trim() : "";
    const phone = typeof obj.phone === "string" ? obj.phone.trim() : "";
    const college = typeof obj.college === "string" ? obj.college.trim() : "";
    const email = typeof obj.email === "string" ? obj.email.trim().toLowerCase() : "";
    const year = typeof obj.year === "string" ? obj.year.trim() : "";
    const roll = typeof obj.roll === "string" ? obj.roll.trim() : "";

    if (!name) {
      return { ok: false, error: `Team member ${i + 2} name is required` };
    }
    if (!phone) {
      return { ok: false, error: `Team member ${i + 2} phone number is required` };
    }
    if (!college) {
      return { ok: false, error: `Team member ${i + 2} college name is required` };
    }

    const cleanMember: SanitizedTeamMember = { name, phone, college };
    if (email) cleanMember.email = email;
    if (year) cleanMember.year = year;
    if (roll) cleanMember.roll = roll;
    sanitized.push(cleanMember);
  }

  return { ok: true, value: sanitized };
}

/**
 * Validates total team size (leader + additional members) against authoritative bounds.
 */
export function validateTeamSize(params: {
  totalMembers: number;
  minTeamSize: number;
  maxTeamSize: number;
  eventName?: string;
}): ValidationResult<number> {
  const { totalMembers, minTeamSize, maxTeamSize, eventName } = params;
  const label = eventName?.trim() || "This event";
  const max = Math.max(1, Math.floor(maxTeamSize));
  const min = Math.max(1, Math.min(Math.floor(minTeamSize), max));

  if (!Number.isInteger(totalMembers) || totalMembers < 1) {
    return { ok: false, error: `${label} requires at least ${min} participant(s)` };
  }
  if (totalMembers < min) {
    return { ok: false, error: `${label} requires at least ${min} participant(s)` };
  }
  if (totalMembers > max) {
    return { ok: false, error: `${label} allows at most ${max} participant(s)` };
  }
  return { ok: true, value: totalMembers };
}

/**
 * Validates optional payment_upi_id for spot registrations.
 * - UPI payments: `null`/`undefined` permitted for legacy v1.0.9 clients; any supplied
 *   value must strictly match one of the 3 approved UPI IDs.
 * - Cash/waived payments: `payment_upi_id` must be null/omitted.
 */
export function validatePaymentUpiId(
  paymentMethod: string,
  rawUpiId: unknown,
): ValidationResult<string | null> {
  const method = String(paymentMethod ?? "").trim().toLowerCase();
  if (rawUpiId === undefined || rawUpiId === null || rawUpiId === "") {
    return { ok: true, value: null };
  }
  if (typeof rawUpiId !== "string") {
    return { ok: false, error: "Selected UPI account must be a string" };
  }
  const normalized = rawUpiId.trim().toLowerCase();
  if (!normalized) {
    return { ok: true, value: null };
  }
  if (method === "cash" || method === "waived") {
    return { ok: false, error: "Cash or waived payments must not include a UPI destination" };
  }
  if (method !== "upi") {
    return { ok: false, error: "Unsupported payment method" };
  }
  if (!APPROVED_UPI_ID_SET.has(normalized)) {
    return { ok: false, error: "Selected UPI account is not approved" };
  }
  return { ok: true, value: normalized };
}

