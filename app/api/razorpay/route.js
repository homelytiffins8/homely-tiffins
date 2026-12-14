import { createClient } from "@supabase/supabase-js";
import crypto from "crypto";

export const dynamic = "force-dynamic";
export const runtime = "nodejs";

// ─────────────────────────────────────────────────────────────
// RAZORPAY (owner, 14 Dec 2026)
//   POST { action: "create", kind: "order", htId, amount }   → Razorpay order for a Homely order
//   POST { action: "create", kind: "topup", amount }         → for a Wallet top-up (signed-in customer)
//   POST { action: "verify", razorpay_order_id, razorpay_payment_id, razorpay_signature, placeFailed? }
//        → checks the payment with Razorpay and marks the order paid / credits the Wallet
//          (placeFailed: the order could not be placed → refund)
//   POST { action: "reconcile" } (staff only) → catches payments whose customer closed the app,
//        refunds paid orders that were rejected and payments that never became an order.
// Secrets (Vercel env): RAZORPAY_KEY_ID, RAZORPAY_KEY_SECRET, SUPABASE_SERVICE_ROLE_KEY.
// Staging and production share one Razorpay account: every Razorpay order carries
// notes.env, and each deploy only touches payments of its own env.
// DB side: supabase/migrations/20261214100000_razorpay.sql
// ─────────────────────────────────────────────────────────────

const IS_PROD = process.env.VERCEL_ENV === "production";
const ENV = IS_PROD ? "prod" : "staging";
const SUPABASE_URL = IS_PROD ? "https://locesmksvetbdhsvgqip.supabase.co" : "https://ktwaesobvvqzzhadrdoa.supabase.co";
const SUPABASE_ANON_KEY = IS_PROD ? "sb_publishable_A24gDavt6HAX7sreGI9vQA_ol2PO1Yb" : "sb_publishable_dwkOUIJJ4oU2xIR0l6kDHg_zw9rHkIQ";
const NO_ORDER_REFUND_AFTER_MS = 15 * 60 * 1000; // paid but no order after 15 min → refund

let _db = null;
function db() {
  if (!process.env.SUPABASE_SERVICE_ROLE_KEY) return null;
  if (!_db) _db = createClient(SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } });
  return _db;
}
let _auth = null;
function authClient() {
  if (!_auth) _auth = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { auth: { persistSession: false } });
  return _auth;
}

const json = (body, status = 200) => Response.json(body, { status });
const fail = (error, status = 400) => json({ ok: false, error }, status);

async function rzp(path, { method = "GET", body } = {}) {
  const auth = Buffer.from(`${process.env.RAZORPAY_KEY_ID}:${process.env.RAZORPAY_KEY_SECRET}`).toString("base64");
  const res = await fetch(`https://api.razorpay.com/v1${path}`, {
    method,
    headers: { Authorization: `Basic ${auth}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    cache: "no-store",
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    const msg = data?.error?.description || `Razorpay ${res.status}`;
    const err = new Error(msg); err.status = res.status; err.rzp = data?.error; throw err;
  }
  return data;
}

async function rpc(name, args) {
  const { data, error } = await db().rpc(name, args);
  if (error) throw new Error(`${name}: ${error.message}`);
  return data;
}

// Signed-in customer (or staff) from the request's Supabase session.
async function userFrom(request) {
  const h = request.headers.get("authorization") || "";
  const token = h.startsWith("Bearer ") ? h.slice(7) : "";
  if (!token || token === SUPABASE_ANON_KEY) return null;
  const { data, error } = await authClient().auth.getUser(token);
  if (error || !data?.user) return null;
  return data.user;
}
const phoneOf = (user) => {
  const d = String(user?.phone || "").replace(/\D/g, "");
  return d.length >= 10 ? d.slice(-10) : null;
};
const isStaff = (user) => user?.app_metadata?.role === "staff";

// ── create ──
async function createOrder(request, body) {
  const kind = body.kind;
  let amount, receipt, notes;
  if (kind === "order") {
    const htId = String(body.htId || "");
    if (!/^[A-Za-z0-9_-]{6,40}$/.test(htId)) return fail("Invalid order");
    // Paying an order that already exists (cash → pay online): charge what it really costs.
    const { data: existing } = await db().from("orders").select("id,total,pay_method,pay_status,status").eq("id", htId).maybeSingle();
    if (existing) {
      if (existing.status === "rejected" || existing.pay_status === "paid" || !["to_check", "unpaid"].includes(existing.pay_status || "")) {
        return fail("This order doesn't need a payment. Please refresh the page.");
      }
      amount = Number(existing.total);
    } else {
      amount = Math.round(Number(body.amount) * 100) / 100;
    }
    if (!(amount >= 1 && amount <= 20000)) return fail("Invalid amount");
    receipt = htId;
    notes = { kind: "order", htId, env: ENV };
  } else if (kind === "topup") {
    const user = await userFrom(request);
    const phone = phoneOf(user);
    if (!user || !phone || isStaff(user)) return fail("Please sign in to My Homely to add money", 401);
    const { data: info } = await db().rpc("payments_public_info");
    amount = Number(body.amount);
    const ok = (info?.topups || []).some(t => Number(t.amount) === amount);
    if (!ok) return fail("Please choose one of the top-up amounts");
    receipt = `topup-${phone}-${Date.now().toString(36)}`;
    notes = { kind: "topup", phone, env: ENV };
  } else {
    return fail("Invalid request");
  }
  const order = await rzp("/orders", { method: "POST", body: { amount: Math.round(amount * 100), currency: "INR", receipt, notes } });
  return json({ ok: true, keyId: process.env.RAZORPAY_KEY_ID, orderId: order.id, amount: order.amount, currency: order.currency });
}

// ── one payment: apply it, or refund it ──
async function refund(payment, kind, ref, reason) {
  try {
    if (Number(payment.amount_refunded || 0) > 0) return "refunded";
    await rzp(`/payments/${payment.id}/refund`, { method: "POST", body: { notes: { reason: String(reason).slice(0, 250) } } });
    await rpc("rzp_mark", { p_payment_id: payment.id, p_rzp_order_id: payment.order_id, p_kind: kind, p_ref: ref, p_amount: payment.amount / 100, p_status: "refunded", p_note: reason });
    return "refunded";
  } catch (e) {
    console.error("[razorpay] refund failed", payment.id, e.message);
    await rpc("rzp_mark", { p_payment_id: payment.id, p_rzp_order_id: payment.order_id, p_kind: kind, p_ref: ref, p_amount: payment.amount / 100, p_status: "refund_failed", p_note: `${reason} · refund failed: ${e.message}` }).catch(() => {});
    return "refund_failed";
  }
}

async function processPayment(payment, { placeFailed = false } = {}) {
  if (!payment?.order_id) return { status: "ignored" };
  const order = await rzp(`/orders/${payment.order_id}`);
  const notes = order.notes || {};
  if (notes.env !== ENV) return { status: "other_env" };
  const kind = notes.kind === "topup" ? "topup" : "order";
  // Card payments can wait "authorized"; take the money only for our own orders.
  if (payment.status === "authorized") {
    payment = await rzp(`/payments/${payment.id}/capture`, { method: "POST", body: { amount: payment.amount, currency: payment.currency || "INR" } });
  }
  if (payment.status !== "captured") return { status: payment.status || "not_paid" };
  const rupees = payment.amount / 100;

  if (kind === "topup") {
    const r = await rpc("rzp_apply_topup", { p_phone: notes.phone, p_payment_id: payment.id, p_rzp_order_id: order.id, p_amount: rupees });
    if (r === "bad_amount") return { status: await refund(payment, "topup", null, "Top-up amount not allowed") };
    return { status: r === "already" ? "paid" : r, kind, amount: rupees };
  }

  const htId = notes.htId;
  const r = await rpc("rzp_apply_order", { p_order_id: htId, p_payment_id: payment.id, p_rzp_order_id: order.id, p_amount: rupees });
  if (r === "paid" || r === "already" || r === "mismatch") return { status: r === "already" ? "paid" : r, kind, orderId: htId, amount: rupees };
  if (r === "no_order") {
    const age = Date.now() - Number(payment.created_at || 0) * 1000;
    if (placeFailed || age > NO_ORDER_REFUND_AFTER_MS) {
      return { status: await refund(payment, "order", htId, "Order was not placed"), kind, orderId: htId, amount: rupees };
    }
    return { status: "waiting", kind, orderId: htId };
  }
  const why = r === "rejected" ? "Order not accepted" : r === "duplicate" ? "Order was already paid" : "Order did not need this payment";
  return { status: await refund(payment, "order", htId, why), kind, orderId: htId, amount: rupees };
}

// ── verify (customer, right after paying) ──
async function verify(body) {
  const oid = String(body.razorpay_order_id || "");
  const pid = String(body.razorpay_payment_id || "");
  const sig = String(body.razorpay_signature || "");
  if (!oid || !pid || !/^[0-9a-f]{64}$/.test(sig)) return fail("Invalid payment details");
  const expected = crypto.createHmac("sha256", process.env.RAZORPAY_KEY_SECRET).update(`${oid}|${pid}`).digest("hex");
  if (!crypto.timingSafeEqual(Buffer.from(expected), Buffer.from(sig))) return fail("Payment could not be verified", 400);
  const payment = await rzp(`/payments/${pid}`);
  if (payment.order_id !== oid) return fail("Payment could not be verified", 400);
  const result = await processPayment(payment, { placeFailed: !!body.placeFailed });
  return json({ ok: true, ...result, paymentId: pid });
}

// ── reconcile (staff dashboard, every few minutes) ──
async function reconcile(request) {
  const user = await userFrom(request);
  if (!isStaff(user)) return fail("Not allowed", 403);
  const since = Math.floor(Date.now() / 1000) - 3 * 24 * 3600;
  const known = new Set(await rpc("rzp_known_payments", { p_since: new Date(since * 1000).toISOString() }));
  const list = await rzp(`/payments?from=${since}&count=100`);
  const out = [];
  for (const p of list.items || []) {
    if (known.has(p.id) || !["captured", "authorized"].includes(p.status) || Number(p.amount_refunded || 0) > 0) continue;
    try {
      const r = await processPayment(p);
      if (!["other_env", "ignored", "waiting"].includes(r.status)) out.push({ paymentId: p.id, ...r });
    } catch (e) { console.error("[razorpay] reconcile", p.id, e.message); }
  }
  for (const d of await rpc("rzp_due_refunds", {})) {
    try {
      const p = await rzp(`/payments/${d.paymentId}`);
      out.push({ paymentId: d.paymentId, orderId: d.orderId, status: await refund(p, "order", d.orderId, "Order not accepted") });
    } catch (e) { console.error("[razorpay] due refund", d.paymentId, e.message); }
  }
  return json({ ok: true, changed: out.length, results: out });
}

export async function POST(request) {
  if (!process.env.RAZORPAY_KEY_ID || !process.env.RAZORPAY_KEY_SECRET) {
    return fail("Online payment isn't set up yet. Please pay by cash or Homely Wallet.", 503);
  }
  if (!db()) return fail("Online payment isn't set up yet (server key missing).", 503);
  let body;
  try { body = await request.json(); } catch { return fail("Invalid request"); }
  try {
    if (body.action === "create") return await createOrder(request, body);
    if (body.action === "verify") return await verify(body);
    if (body.action === "reconcile") return await reconcile(request);
    return fail("Invalid request");
  } catch (e) {
    console.error("[razorpay]", body?.action, e.message);
    return fail(e.status && e.status < 500 ? e.message : "Payment server error. Please try again.", 502);
  }
}
