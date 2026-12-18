import { createClient } from "@supabase/supabase-js";

const expectedUrl = window.location.hostname === "factory-app-psi.vercel.app"
  ? "https://qxucepnpluwygltfcnsz.supabase.co"
  : "https://cyjtbbkurmqyohbdmhbq.supabase.co";
const url = import.meta.env.VITE_SUPABASE_URL;
const key = import.meta.env.VITE_SUPABASE_ANON_KEY;
if (url !== expectedUrl || !key) {
  throw new Error("Database configuration does not match this deployment.");
}

function normalizePhone(value) {
  const compact = String(value || "").trim().replace(/[^0-9+]/g, "");
  const international = compact.startsWith("00") ? `+${compact.slice(2)}` : compact;
  return /^\+[1-9][0-9]{7,14}$/.test(international) ? international : "";
}

export function managedPhoneAuthEmail(value) {
  const phone = normalizePhone(value);
  return phone ? `phone.${phone.slice(1)}@nextep.local` : "";
}

const client = createClient(url, key);
const signInWithPassword = client.auth.signInWithPassword.bind(client.auth);
client.auth.signInWithPassword = (credentials) => {
  if (credentials?.phone && !credentials?.email) {
    const email = managedPhoneAuthEmail(credentials.phone);
    if (!email) return signInWithPassword(credentials);
    return signInWithPassword({ email, password: credentials.password });
  }
  return signInWithPassword(credentials);
};

export const supabase = client;
