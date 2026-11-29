// =====================================================================
// ORLEOO — Edge Function « orleoo-stripe » : reçoit les alertes de Stripe pour les abonnements vendeurs
//
// Stripe appelle cette adresse après chaque paiement, renouvellement, changement de formule ou résiliation.
// Chaque alerte est signée par Stripe : la signature est vérifiée avant toute action.
// Secrets (Supabase > Edge Functions > Secrets, JAMAIS dans le site) :
//   STRIPE_WEBHOOK_SECRET   secret de signature de l'alerte (whsec_…), donné par Stripe
// SUPABASE_URL et SUPABASE_SERVICE_ROLE_KEY sont fournis automatiquement.
// À déployer avec la vérification JWT désactivée (la signature Stripe la remplace).
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SECRET = Deno.env.get("STRIPE_WEBHOOK_SECRET") ?? "";
const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const TOLERANCE = 300; // secondes
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function same(a: string, b: string) {
  if (!a || a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
async function hmacHex(key: string, msg: string) {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(msg));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
async function verify(raw: string, header: string) {
  const parts = Object.fromEntries(header.split(",").map((p) => p.split("=").map((x) => x.trim())).filter((p) => p.length === 2).map(([k, v]) => [k, v]));
  const all = header.split(",").filter((p) => p.trim().startsWith("v1=")).map((p) => p.trim().slice(3));
  const t = Number(parts["t"]);
  if (!t || Math.abs(Date.now() / 1000 - t) > TOLERANCE || !all.length) return false;
  const expected = await hmacHex(SECRET, `${t}.${raw}`);
  return all.some((s) => same(s, expected));
}
const ts = (s?: number | null) => (s ? new Date(s * 1000).toISOString() : null);

Deno.serve(async (req) => {
  if (req.method !== "POST" || !SECRET) return new Response("Interdit", { status: 403 });
  const raw = await req.text();
  if (!(await verify(raw, req.headers.get("stripe-signature") ?? ""))) return new Response("Signature invalide", { status: 400 });
  let ev: any;
  try { ev = JSON.parse(raw); } catch { return new Response("JSON invalide", { status: 400 }); }
  const o = ev?.data?.object ?? {};
  let args: Record<string, unknown> | null = null;

  if (ev.type === "checkout.session.completed" && o.mode === "subscription" && typeof o.customer === "string") {
    const user = typeof o.client_reference_id === "string" && UUID.test(o.client_reference_id) ? o.client_reference_id : null;
    args = { p_customer: o.customer, p_user: user, p_subscription: typeof o.subscription === "string" ? o.subscription : null,
      p_status: null, p_plan: null, p_period_start: null, p_period_end: null, p_cancel_at_end: null };
  } else if (["customer.subscription.created", "customer.subscription.updated", "customer.subscription.deleted"].includes(ev.type) && typeof o.customer === "string") {
    const item = o.items?.data?.[0] ?? {};
    const plan = item.price?.metadata?.plan ?? o.metadata?.plan ?? null;   // la formule suit le prix (changement depuis l’espace Stripe)
    args = { p_customer: o.customer, p_user: null, p_subscription: o.id ?? null,
      p_status: ev.type === "customer.subscription.deleted" ? "canceled" : String(o.status ?? ""),
      p_plan: plan, p_period_start: ts(o.current_period_start ?? item.current_period_start),
      p_period_end: ts(o.current_period_end ?? item.current_period_end), p_cancel_at_end: !!o.cancel_at_period_end };
  }
  if (args) {
    const { error } = await admin.rpc("stripe_apply", args);
    if (error) { console.error("stripe_apply", ev.type, error.message); return new Response("Erreur", { status: 500 }); }   // Stripe réessaiera
  }
  return new Response(JSON.stringify({ ok: true }), { headers: { "Content-Type": "application/json" } });
});
