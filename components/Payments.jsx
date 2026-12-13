import { useState, useEffect, useCallback, Fragment } from "react";
import { createPortal } from "react-dom";
import QRCode from "qrcode";

// ─────────────────────────────────────────────────────────────
// SAME-DAY PAYMENTS (owner, 6 Dec 2026)
// Checkout pays by UPI (free UPI link + QR + "I've paid", staff confirm),
// Homely Wallet (prepaid, staff confirm each top-up) or Pay later (only for
// customers the owner allows; everyone until the start date).
// Server side: supabase/migrations/20261206100000_same_day_payments.sql
//   payments_public_info · my_payment_options · my_wallet · my_wallet_topup
//   staff_set_order_payment · staff_wallet_overview · staff_wallet_check
//   staff_wallet_adjust · staff_pay_later_list · staff_pay_later_set
// ─────────────────────────────────────────────────────────────

const P = {
  orange: "#E8781A", orangeDeep: "#C4620F", orangeBg: "#FDF0E4", green: "#2D6A4F", greenBg: "#ECF7F2",
  ink: "#1A1208", inkMid: "#5C4A2A", inkLight: "#A89070", border: "#E8DDD0", cream: "#FDFAF6",
  red: "#C0392B", redBg: "#FDEAEA", blue: "#0D47A1", blueBg: "#E3F2FD", amber: "#8A5A00", amberBg: "#FFF3CD",
  brown: "#3B2A1A", peach: "#F6E6D0",
};
const SERIF = "'Playfair Display', Georgia, serif";
export const fmtRs = (n) => "₹" + Math.round(Number(n) || 0).toLocaleString("en-IN");
const fmtDay = (ymd, addDays = 0) => {
  if (!ymd) return "";
  const d = new Date(ymd + "T00:00:00");
  if (isNaN(d)) return ymd;
  d.setDate(d.getDate() + addDays);
  return d.toLocaleDateString("en-IN", { day: "numeric", month: "short" });
};
const errMsg = (e) => String((e && e.message) || e || "Something went wrong").replace(/^(INVALID_ORDER|NOT_FOUND|NOT_AUTHORIZED):\s*/, "");
const isMobile = () => typeof navigator !== "undefined" && /Android|iPhone|iPad|iPod/i.test(navigator.userAgent || "");
const isIOS = () => typeof navigator !== "undefined" && /iPad|iPhone|iPod/i.test(navigator.userAgent || "");

// ── public settings (one fetch per page load, refreshed after 5 min) ──
let infoCache = null;
let infoAt = 0;
let infoPromise = null;
function fetchInfo(supabase) {
  if (infoCache && Date.now() - infoAt < 5 * 60 * 1000) return Promise.resolve(infoCache);
  if (!infoPromise) {
    infoPromise = supabase.rpc("payments_public_info").then(({ data, error }) => {
      infoPromise = null;
      if (error || !data) return infoCache || { enabled: false, failed: true };
      infoCache = data; infoAt = Date.now();
      return data;
    }, () => { infoPromise = null; return infoCache || { enabled: false, failed: true }; });
  }
  return infoPromise;
}
// null until loaded; then { enabled, upiId, payeeName, startDate, strict, bannerUntil, topups }
export function usePaymentsInfo(supabase) {
  const [info, setInfo] = useState(infoCache);
  useEffect(() => {
    let alive = true;
    fetchInfo(supabase).then(d => { if (alive) setInfo(d); });
    return () => { alive = false; };
  }, [supabase]);
  return info;
}

// Wallet balance + Pay-later status for the person on this device.
export function usePaymentOptions(supabase, key) {
  const [opts, setOpts] = useState(null);
  const reload = useCallback(async () => {
    const { data, error } = await supabase.rpc("my_payment_options");
    setOpts(error ? { failed: true, payLater: { allowed: false } } : data);
  }, [supabase]);
  useEffect(() => { setOpts(null); reload(); }, [reload, key]);
  return [opts, reload];
}

export const orderPayRef = (id) => "HT-" + String(id || "").slice(-6).toUpperCase();
export function newTopupRef() {
  const abc = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const buf = new Uint8Array(6);
  try { crypto.getRandomValues(buf); } catch { for (let i = 0; i < 6; i++) buf[i] = Math.floor(Math.random() * 256); }
  return "HTW-" + Array.from(buf, b => abc[b % abc.length]).join("");
}

// UPI deep links. The UPI ID stays unencoded (some apps reject "%40").
export function upiLinks({ upiId, payeeName, amount, note }) {
  const q = `pa=${upiId}&pn=${encodeURIComponent(payeeName || "Homely Tiffins")}&am=${(Number(amount) || 0).toFixed(2)}&cu=INR&tn=${encodeURIComponent(note || "")}`;
  return {
    any: "upi://pay?" + q,
    gpay: (isIOS() ? "gpay://upi/pay?" : "tez://upi/pay?") + q,
    phonepe: "phonepe://pay?" + q,
    paytm: "paytmmp://pay?" + q,
  };
}

// ─────────────────────────────────────────────
// RAZORPAY (14 Dec 2026): when payments config has gateway "razorpay", "Pay now"
// opens Razorpay Checkout. The server (/api/razorpay) creates the Razorpay order,
// checks the payment and marks the order paid / credits the Wallet.
// ─────────────────────────────────────────────
export const isOnlineGateway = (info) => info?.gateway === "razorpay";
export const RZP_CANCELLED = "RZP_CANCELLED";
let rzpScript = null;
function loadRazorpay() {
  if (typeof window !== "undefined" && window.Razorpay) return Promise.resolve();
  if (!rzpScript) {
    rzpScript = new Promise((resolve, reject) => {
      const s = document.createElement("script");
      s.src = "https://checkout.razorpay.com/v1/checkout.js";
      s.async = true;
      s.onload = () => resolve();
      s.onerror = () => { rzpScript = null; reject(new Error("Couldn't open the payment screen. Please check your internet and try again.")); };
      document.body.appendChild(s);
    });
  }
  return rzpScript;
}
async function rzpApi(supabase, body) {
  let token = null;
  try { const { data } = await supabase.auth.getSession(); token = data?.session?.access_token || null; } catch { /* guest */ }
  let res;
  try {
    res = await fetch("/api/razorpay", {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(body),
    });
  } catch { throw new Error("No internet connection. Please try again."); }
  const data = await res.json().catch(() => ({}));
  if (!res.ok || data.ok === false) throw new Error(data.error || "Payment server error. Please try again.");
  return data;
}
// Opens Razorpay; resolves with { razorpay_payment_id, razorpay_order_id, razorpay_signature }
// once paid, rejects with code RZP_CANCELLED if the customer closes it.
export async function payOnline(supabase, { kind, htId, amount, name, phone, description }) {
  const [, o] = await Promise.all([loadRazorpay(), rzpApi(supabase, { action: "create", kind, htId, amount })]);
  return new Promise((resolve, reject) => {
    const rp = new window.Razorpay({
      key: o.keyId, order_id: o.orderId, amount: o.amount, currency: o.currency || "INR",
      name: "Homely Tiffins", description: description || "Homely Tiffins",
      image: `${window.location.origin}/logo.png`,
      prefill: { name: name || "", contact: phone || "" },
      theme: { color: "#E8781A" },
      handler: (resp) => resolve(resp),
      modal: { ondismiss: () => reject(Object.assign(new Error("Payment cancelled"), { code: RZP_CANCELLED })) },
    });
    rp.open();
  });
}
// After paying: the server checks the payment. placeFailed = the order couldn't be placed → refund.
export const verifyOnline = (supabase, resp, placeFailed = false) => rzpApi(supabase, { action: "verify", ...resp, placeFailed });
export const reconcileOnline = (supabase) => rzpApi(supabase, { action: "reconcile" });
const paidOnline = (o) => o?.payMethod === "upi" && /^pay_/.test(o?.payRef || "");

// What an order's payment looks like, also for orders placed a moment ago
// (the customer can't read the orders table, so derive it from payMethod).
export function payStatusOf(o) {
  if (!o) return null;
  if (o.payStatus) return o.payStatus;
  if (o.payMethod === "wallet" || o.payMethod === "free") return "paid";
  if (o.payMethod === "upi" || o.payMethod === "cash") return "to_check";
  if (o.payMethod === "later") return "later";
  return null;
}
const METHOD_LABEL = { upi: "UPI", wallet: "WALLET", later: "PAY LATER", free: "FREE", cash: "CASH" };
export function PayBadge({ order, style, customer = false }) {
  const st = payStatusOf(order);
  if (!st) return null;
  const m = paidOnline(order) ? "ONLINE" : METHOD_LABEL[order.payMethod] || "";
  const cash = order.payMethod === "cash";
  const cfg = {
    paid:     { t: `PAID${m && m !== "PAY LATER" ? " · " + m : ""}`, c: P.green, bg: P.greenBg },
    to_check: cash
      ? (customer ? { t: "CASH ON DELIVERY", c: P.amber, bg: P.amberBg } : { t: "COLLECT CASH", c: P.amber, bg: P.amberBg })
      : customer ? { t: "PAYMENT BEING CHECKED", c: P.amber, bg: P.amberBg } : { t: "PAYMENT TO CHECK", c: P.red, bg: P.redBg },
    unpaid:   cash
      ? (customer ? { t: "CASH NOT RECEIVED", c: P.red, bg: P.redBg } : { t: "CASH NOT COLLECTED", c: P.red, bg: P.redBg })
      : customer ? { t: "PAYMENT NOT RECEIVED", c: P.red, bg: P.redBg } : { t: "NOT RECEIVED · TO COLLECT", c: P.red, bg: P.redBg },
    later:    { t: "PAY LATER", c: P.blue, bg: P.blueBg },
  }[st];
  if (!cfg) return null;
  return <span style={{ display: "inline-block", fontSize: 10.5, fontWeight: 800, letterSpacing: 0.3, color: cfg.c, background: cfg.bg, borderRadius: 20, padding: "3px 9px", whiteSpace: "nowrap", ...style }}>{cfg.t}</span>;
}

// ─────────────────────────────────────────────
// UPI PAY SCREEN — app buttons, QR, UPI ID, "I've paid"
// ─────────────────────────────────────────────
export function UpiPayScreen({ info, amount, refCode, title, cancelLabel = "Cancel", onPaid, onCancel, wide = false }) {
  const [qr, setQr] = useState("");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState("");
  const [copied, setCopied] = useState(false);
  const links = upiLinks({ upiId: info.upiId, payeeName: info.payeeName, amount, note: refCode });
  const mobile = isMobile();

  useEffect(() => {
    let alive = true;
    QRCode.toDataURL(links.any, { margin: 1, width: 360, errorCorrectionLevel: "M", color: { dark: "#1A1208", light: "#FFFFFF" } })
      .then(u => { if (alive) setQr(u); }).catch(() => {});
    return () => { alive = false; };
  }, [links.any]);
  useEffect(() => {
    const prev = document.body.style.overflow;
    document.body.style.overflow = "hidden";
    return () => { document.body.style.overflow = prev; };
  }, []);

  const copy = async () => {
    try { await navigator.clipboard.writeText(info.upiId); setCopied(true); setTimeout(() => setCopied(false), 1800); } catch { /* ignore */ }
  };
  const paid = async () => {
    setErr(""); setBusy(true);
    try { await onPaid(); } catch (e) { setErr(errMsg(e)); setBusy(false); }
  };
  const open = (href) => { try { window.location.href = href; } catch { /* ignore */ } };

  const appBtn = { border: `1.5px solid ${P.border}`, borderRadius: 12, background: "#fff", padding: "13px 6px", fontFamily: "inherit", fontWeight: 800, fontSize: 14, color: P.ink, cursor: "pointer" };
  const qrBox = qr && (
    <div style={{ textAlign: "center" }}>
      <img src={qr} alt={`UPI QR code to pay ${fmtRs(amount)} to Homely Tiffins`} style={{ width: wide && !mobile ? 230 : 190, height: "auto", border: `1px solid ${P.border}`, borderRadius: 12, padding: 6, background: "#fff" }} />
      <div style={{ fontSize: 12, color: P.inkMid, marginTop: 6, lineHeight: 1.45 }}>
        {mobile
          ? <>On this phone? <a href={qr} download={`homely-pay-${refCode}.png`} style={{ color: P.orange, fontWeight: 800 }}>Save the QR</a>, then in your UPI app tap <b>Scan → upload from gallery</b>.</>
          : <>Scan with GPay, PhonePe, Paytm or any UPI app.</>}
      </div>
    </div>
  );

  // Portal: the checkout sheet scrolls and animates, which would trap a fixed overlay inside it.
  return createPortal(
    <div role="dialog" aria-modal="true" aria-label="Pay by UPI" style={{ position: "fixed", inset: 0, zIndex: 900, background: "rgba(26,18,8,0.55)", overflowY: "auto", WebkitOverflowScrolling: "touch" }}>
      <div style={{ maxWidth: 440, margin: mobile ? "0 auto" : "32px auto", minHeight: mobile ? "100%" : undefined, background: P.cream, borderRadius: mobile ? 0 : 18, padding: "22px 18px 26px", boxShadow: "0 12px 40px rgba(0,0,0,0.25)", fontFamily: "'Nunito', system-ui, sans-serif", color: P.ink }}>
        <div style={{ textAlign: "center" }}>
          <div style={{ fontSize: 12.5, color: P.inkLight }}>{title || "Homely Tiffins"} · {refCode}</div>
          <div style={{ fontFamily: SERIF, fontWeight: 800, fontSize: 38, color: P.brown, margin: "2px 0" }}>{fmtRs(amount)}</div>
          <div style={{ fontSize: 13, color: P.inkMid }}>to <b>{info.payeeName || "Homely Tiffins"}</b></div>
        </div>

        {mobile && (
          <>
            <div style={{ fontSize: 13, color: P.inkMid, textAlign: "center", margin: "16px 0 8px" }}>Tap your UPI app. The amount and order number are filled in for you.</div>
            <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8 }}>
              <button type="button" style={appBtn} onClick={() => open(links.gpay)}>GPay</button>
              <button type="button" style={appBtn} onClick={() => open(links.phonepe)}>PhonePe</button>
              <button type="button" style={appBtn} onClick={() => open(links.paytm)}>Paytm</button>
              <button type="button" style={appBtn} onClick={() => open(links.any)}>Other UPI app</button>
            </div>
            <div style={{ display: "flex", alignItems: "center", gap: 10, margin: "16px 0 12px", color: P.inkLight, fontSize: 12 }}>
              <div style={{ flex: 1, height: 1, background: P.border }} />or scan the QR<div style={{ flex: 1, height: 1, background: P.border }} />
            </div>
          </>
        )}
        <div style={{ marginTop: mobile ? 0 : 18 }}>{qrBox}</div>

        <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8, border: `1px solid ${P.border}`, background: "#fff", borderRadius: 10, padding: "10px 12px", marginTop: 14, fontSize: 13.5 }}>
          <span style={{ minWidth: 0, overflowWrap: "anywhere" }}>UPI ID: <b>{info.upiId}</b></span>
          <button type="button" onClick={copy} style={{ border: "none", background: "none", color: P.orange, fontWeight: 800, fontSize: 13, cursor: "pointer", fontFamily: "inherit", flexShrink: 0 }}>{copied ? "Copied ✓" : "Copy"}</button>
        </div>
        <div style={{ fontSize: 12, color: P.inkMid, marginTop: 6, lineHeight: 1.45 }}>
          Paying to the UPI ID by hand? Please write <b>{refCode}</b> in the note so we can match your payment.
        </div>

        <div style={{ fontSize: 11.5, fontWeight: 800, letterSpacing: 0.8, textTransform: "uppercase", color: P.inkMid, margin: "18px 0 8px" }}>After paying</div>
        {err && <div style={{ background: P.redBg, color: P.red, borderRadius: 10, padding: "9px 11px", fontSize: 13, fontWeight: 600, marginBottom: 10, lineHeight: 1.4 }}>{err}</div>}
        <button type="button" onClick={paid} disabled={busy} style={{ display: "block", width: "100%", border: "none", borderRadius: 12, padding: 15, background: busy ? "#7FA595" : P.green, color: "#fff", fontFamily: "inherit", fontWeight: 800, fontSize: 16, cursor: busy ? "wait" : "pointer" }}>
          {busy ? "Please wait…" : `✓ I've paid ${fmtRs(amount)}`}
        </button>
        <div style={{ fontSize: 12, color: P.inkLight, textAlign: "center", marginTop: 8, lineHeight: 1.45 }}>
          Tap only after the money has gone. We check every payment.<br />Payment didn't go through? Just try your UPI app again.
        </div>
        <button type="button" onClick={onCancel} disabled={busy} style={{ display: "block", margin: "14px auto 0", border: "none", background: "none", color: P.inkMid, fontFamily: "inherit", fontWeight: 700, fontSize: 14, cursor: "pointer", padding: 8 }}>{cancelLabel}</button>
      </div>
    </div>,
    document.body
  );
}

// ─────────────────────────────────────────────
// CHECKOUT — "How will you pay?"
// ─────────────────────────────────────────────
// Which ways to pay this person can use right now, for this total.
export function payChoices(info, opts, total, signedIn) {
  if (!info || !info.enabled) return null;
  const wallet = opts?.wallet || null;
  const bal = Number(wallet?.balance || 0);
  const pl = opts?.payLater || { allowed: false };
  const plLeft = pl.reason === "ok" ? Number(pl.limit || 0) - Number(pl.due || 0) : Infinity;
  return {
    walletOk: !!(signedIn && wallet && bal >= total),
    walletBal: bal, walletPending: Number(wallet?.pending || 0),
    laterShown: !!pl.allowed,
    laterOk: !!pl.allowed && total <= plLeft,
    laterInfo: pl,
    cashOk: info.cash !== false,
  };
}
export function defaultPayMethod(info, opts, total, signedIn) {
  const c = payChoices(info, opts, total, signedIn);
  if (!c) return null;
  return c.walletOk ? "wallet" : "upi";
}

export function PaymentChoice({ info, opts, total, value, onChange, signedIn, onSignIn, onTopUp }) {
  const c = payChoices(info, opts, total, signedIn);
  if (!c) return null;
  const pl = c.laterInfo;
  const opt = (key, enabled, titleEl, desc) => {
    const on = value === key;
    return (
      // Not `disabled`: a disabled button swallows clicks on the "Add money →" /
      // "Sign in to use it →" links inside it. Greyed out + ignores taps instead.
      <button key={key} type="button" aria-disabled={!enabled} onClick={() => enabled && onChange(key)} aria-pressed={on}
        style={{ display: "flex", gap: 10, alignItems: "flex-start", width: "100%", textAlign: "left", fontFamily: "inherit", cursor: enabled ? "pointer" : "default",
          border: `1.5px solid ${on ? P.orange : P.border}`, background: on ? "#FFF8F0" : "#fff", borderRadius: 12, padding: "11px 12px", marginBottom: 8,
          boxShadow: on ? "0 0 0 3px rgba(232,120,26,.12)" : "none", opacity: enabled ? 1 : 0.62 }}>
        <span aria-hidden="true" style={{ width: 18, height: 18, flex: "0 0 18px", marginTop: 2, borderRadius: "50%", border: `2px solid ${on ? P.orange : P.inkLight}`, display: "flex", alignItems: "center", justifyContent: "center" }}>
          {on && <span style={{ width: 9, height: 9, borderRadius: "50%", background: P.orange }} />}
        </span>
        <span style={{ minWidth: 0 }}>
          <span style={{ display: "block", fontWeight: 800, fontSize: 14, color: P.ink }}>{titleEl}</span>
          <span style={{ display: "block", fontSize: 12, color: P.inkMid, marginTop: 2, lineHeight: 1.4 }}>{desc}</span>
        </span>
      </button>
    );
  };
  const pill = (t, col, bg) => <span style={{ fontSize: 10.5, fontWeight: 800, borderRadius: 20, padding: "2px 8px", marginLeft: 6, color: col, background: bg, verticalAlign: 1 }}>{t}</span>;
  const link = (t, fn) => <span role="link" tabIndex={0} onClick={(e) => { e.stopPropagation(); fn && fn(); }} onKeyDown={(e) => { if (e.key === "Enter") { e.stopPropagation(); fn && fn(); } }} style={{ color: P.orange, fontWeight: 800, cursor: "pointer" }}>{t}</span>;

  let walletDesc;
  if (!signedIn) walletDesc = <>Order daily? Add money once and pay in one tap. {onSignIn && link("Sign in to use it →", onSignIn)}</>;
  else if (!opts) walletDesc = "Checking your balance…";
  else if (c.walletOk) walletDesc = <>{fmtRs(total)} will be taken · <b>{fmtRs(c.walletBal - total)} left</b> after this order</>;
  else walletDesc = <>Balance {fmtRs(c.walletBal)}{c.walletPending > 0 ? ` (+${fmtRs(c.walletPending)} being checked)` : ""} · {onTopUp ? link("Add money →", onTopUp) : "add money in My Homely"}</>;

  let laterDesc = null;
  if (c.laterShown) {
    if (pl.reason === "before_start") laterDesc = <>Available till {fmtDay(pl.until, -1)}. From {fmtDay(pl.until)}, please pay by UPI or Homely Wallet.</>;
    else if (pl.reason === "ok") laterDesc = c.laterOk
      ? <>{fmtRs(pl.due)} due so far · limit {fmtRs(pl.limit)}. Please clear it every week.</>
      : Number(pl.due || 0) > 0
        ? <>Over your limit of {fmtRs(pl.limit)}: {fmtRs(pl.due)} is due already. Please clear it, or pay this order by UPI or Wallet.</>
        : <>This order is over your pay-later limit of {fmtRs(pl.limit)}. Please pay it by UPI or Wallet.</>;
    else laterDesc = "Pay at delivery or later.";
  }

  return (
    <div style={{ marginTop: 16 }}>
      <div style={{ fontSize: 11.5, fontWeight: 800, letterSpacing: 0.8, textTransform: "uppercase", color: P.inkMid, marginBottom: 8 }}>How will you pay?</div>
      {c.walletOk && opt("wallet", true, <>Homely Wallet {pill(fmtRs(c.walletBal) + " balance", P.green, P.greenBg)}</>, walletDesc)}
      {isOnlineGateway(info)
        ? opt("upi", true, "Pay online now", "UPI (GPay, PhonePe, Paytm…), cards or net banking · secure payment by Razorpay")
        : opt("upi", true, "Pay now with UPI", "GPay, PhonePe, Paytm or any UPI app · or scan our QR")}
      {c.cashOk && opt("cash", true, "Cash on delivery", <>Pay <b>{fmtRs(total)} in cash</b> when your food arrives. Please keep change ready.</>)}
      {!c.walletOk && opt("wallet", false, <>Homely Wallet {signedIn && opts ? pill(fmtRs(c.walletBal), P.orange, P.orangeBg) : null}</>, walletDesc)}
      {c.laterShown && opt("later", c.laterOk, <>Pay later {pl.reason === "ok" && pill("Allowed for you", P.blue, P.blueBg)}</>, laterDesc)}
    </div>
  );
}
export function confirmLabel(method, total) {
  if (method === "wallet") return `✓ Confirm Order · ${fmtRs(total)} from Wallet`;
  if (method === "upi") return `Pay ${fmtRs(total)} & Confirm Order`;
  if (method === "later") return "✓ Confirm Order · Pay later";
  if (method === "cash") return `✓ Confirm Order · Pay ${fmtRs(total)} cash`;
  return `✓ Confirm Order · ${fmtRs(total)}`;
}

// Order page: what happened to the payment
export function OrderPaymentNote({ order, wide, onOpenWallet, onPayByUpi, online = false }) {
  const st = payStatusOf(order);
  if (!st) return null;
  const box = { borderRadius: 12, padding: "12px 14px", marginBottom: wide ? 18 : 16, fontSize: wide ? 14 : 13, lineHeight: 1.5 };
  if (order.payMethod === "cash") {
    if (order.status === "rejected") return null;
    if (st === "paid") return (
      <div style={{ ...box, background: P.greenBg, border: "1px solid #B9DCCB", color: P.green }}>
        <b>✓ Paid in cash.</b> Thank you!
      </div>
    );
    if (st === "unpaid") return (
      <div style={{ ...box, background: P.redBg, border: "1px solid #F0B8B0", color: P.red }}>
        <b>We didn't get your cash payment of {fmtRs(order.total)}.</b> It's been added to your account. Please pay it soon, or call us on <a href="tel:8006222000" style={{ color: P.red }}>8006222000</a> if you've already paid.
      </div>
    );
    return (
      <div style={{ ...box, background: "#FFF8E1", border: "1.5px solid #EFD27A", color: "#5C4600" }}>
        💵 <b>Cash on delivery: {fmtRs(order.total)}</b><br />
        Please pay the delivery person when your food arrives. Keep change ready if you can.
        {onPayByUpi && order.status !== "delivered" && (
          <div style={{ marginTop: 6, fontSize: wide ? 13 : 12.5 }}>{online ? "Want to pay online instead? " : "Want to pay by UPI instead? "}<span role="link" tabIndex={0} onClick={onPayByUpi} onKeyDown={(e) => { if (e.key === "Enter") onPayByUpi(); }} style={{ color: P.orange, fontWeight: 800, cursor: "pointer" }}>Pay {fmtRs(order.total)} {online ? "online" : "by UPI"}</span></div>
        )}
      </div>
    );
  }
  if (order.status === "rejected") {
    if (order.payMethod === "wallet" && st === "paid") return (
      <div style={{ ...box, background: P.greenBg, border: "1px solid #B9DCCB", color: P.green }}>
        <b>{fmtRs(order.total)} is back in your Homely Wallet.</b> You can use it on your next order.
      </div>
    );
    if (paidOnline(order) && st === "paid") return (
      <div style={{ ...box, background: P.amberBg, border: "1px solid #F3D98B", color: P.amber }}>
        <b>Your {fmtRs(order.total)} is being refunded</b> to the account you paid from. It usually reaches you in 5–7 working days. Questions? Call <a href="tel:8006222000" style={{ color: P.amber }}>8006222000</a>.
      </div>
    );
    if (order.payMethod === "upi" && (st === "paid" || st === "to_check")) return (
      <div style={{ ...box, background: P.amberBg, border: "1px solid #F3D98B", color: P.amber }}>
        <b>Paid {fmtRs(order.total)} by UPI for this order?</b> Call us on <a href="tel:8006222000" style={{ color: P.amber }}>8006222000</a> and we'll sort it out.
      </div>
    );
    return null;
  }
  if (st === "paid") return (
    <div style={{ ...box, background: P.greenBg, border: "1px solid #B9DCCB", color: P.green }}>
      <b>✓ Paid</b>{order.payMethod === "wallet" ? " from your Homely Wallet" : order.payMethod === "upi" ? (paidOnline(order) ? " online" : " by UPI") : ""}. Thank you!
    </div>
  );
  if (st === "to_check") return (
    <div style={{ ...box, background: P.amberBg, border: "1px solid #F3D98B", color: P.amber }}>
      <b>Payment being checked.</b> This changes to ✓ Paid as soon as we see your {fmtRs(order.total)}, usually within a few minutes.
      {onOpenWallet && <div style={{ marginTop: 8, color: P.inkMid }}>Order daily? <span role="link" tabIndex={0} onClick={onOpenWallet} style={{ color: P.orange, fontWeight: 800, cursor: "pointer" }}>Use the Homely Wallet</span> and pay in one tap, with bonus money on bigger top-ups.</div>}
    </div>
  );
  if (st === "unpaid") return (
    <div style={{ ...box, background: P.redBg, border: "1px solid #F0B8B0", color: P.red }}>
      <b>We couldn't find your payment of {fmtRs(order.total)}.</b> Please pay at delivery, or call us on <a href="tel:8006222000" style={{ color: P.red }}>8006222000</a> if you've already paid.
    </div>
  );
  if (st === "later") return (
    <div style={{ ...box, background: P.blueBg, border: "1px solid #B6D2F2", color: P.blue }}>
      <b>Pay later.</b> {fmtRs(order.total)} is added to your account when the order is delivered.
    </div>
  );
  return null;
}

// Home page announcement (until startDate + bannerDays)
export function PaymentsBanner({ info, todayYmd, onWallet, wide }) {
  if (!info || !info.enabled || !info.startDate || !todayYmd || todayYmd > (info.bannerUntil || "")) return null;
  const t2000 = (info.topups || []).find(t => Number(t.amount) === 2000);
  const started = todayYmd >= info.startDate;
  return (
    <div style={{ margin: wide ? "0 0 18px" : "0 0 14px", borderRadius: 16, background: P.peach, border: "1.5px solid #E6C7A2", padding: wide ? "18px 22px" : "14px 16px", fontFamily: "'Nunito', system-ui, sans-serif" }}>
      <div style={{ fontFamily: SERIF, fontWeight: 800, color: P.brown, fontSize: wide ? 22 : 19, lineHeight: 1.2 }}>
        {started ? "Now: pay when you order 🙏" : `From ${fmtDay(info.startDate)}, pay when you order 🙏`}
      </div>
      <p style={{ fontSize: wide ? 14 : 13, color: P.inkMid, marginTop: 6, lineHeight: 1.5 }}>
        No more weekly or monthly bills. Pay by <b>UPI</b> at checkout, or add money to your <b>Homely Wallet</b> once and order in one tap all month.
        {t2000 && Number(t2000.bonus) > 0 && <> Top up {fmtRs(2000)} and get <b>{fmtRs(t2000.bonus)} extra</b>.</>}
      </p>
      {onWallet && (
        <button type="button" onClick={onWallet} style={{ marginTop: 10, border: "none", borderRadius: 10, padding: "9px 16px", background: P.orange, color: "#fff", fontFamily: "inherit", fontWeight: 800, fontSize: 13.5, cursor: "pointer" }}>Set up my Wallet</button>
      )}
    </div>
  );
}

// ─────────────────────────────────────────────
// MY HOMELY → HOMELY WALLET
// ─────────────────────────────────────────────
const KIND_LABEL = { topup: "Added money", bonus: "Top-up bonus", order: "Order", refund: "Refund", adjust: "Adjustment" };
export function WalletPanel({ supabase, wide = false }) {
  const info = usePaymentsInfo(supabase);
  const [w, setW] = useState(null);
  const [err, setErr] = useState("");
  const [amount, setAmount] = useState(2000);
  const [paying, setPaying] = useState(null); // { amount, ref }
  const [payBusy, setPayBusy] = useState(false); // Razorpay open
  const [note, setNote] = useState("");

  const load = useCallback(async () => {
    setErr("");
    const { data, error } = await supabase.rpc("my_wallet");
    if (error) setErr(errMsg(error)); else setW(data);
  }, [supabase]);
  useEffect(() => { load(); }, [load]);
  // While a top-up is being checked, look again every 20 s and when the page comes back.
  const hasPending = (w?.entries || []).some(e => e.status === "pending");
  useEffect(() => {
    if (!hasPending) return;
    const t = setInterval(() => { if (!document.hidden) load(); }, 20000);
    const onVis = () => { if (!document.hidden) load(); };
    document.addEventListener("visibilitychange", onVis);
    return () => { clearInterval(t); document.removeEventListener("visibilitychange", onVis); };
  }, [hasPending, load]);
  useEffect(() => { if (!hasPending && note && w) setNote(""); }, [hasPending]); // eslint-disable-line react-hooks/exhaustive-deps

  if (!info) return <div style={{ padding: 28, textAlign: "center", color: P.inkMid, fontSize: 13 }}>Loading…</div>;
  if (!info.enabled) return <div style={{ padding: 20, color: P.inkMid, fontSize: 14 }}>Homely Wallet isn't available yet.</div>;
  const topups = (info.topups || []).map(t => ({ amount: Number(t.amount), bonus: Number(t.bonus) || 0 }));
  const sel = topups.find(t => t.amount === amount) || topups[topups.length - 1];
  const bal = Number(w?.balance || 0);
  const entries = w?.entries || [];
  const pending = entries.filter(e => e.status === "pending");
  const pl = w?.payLater;

  const online = isOnlineGateway(info);
  const topUpOnline = async (amt) => {
    setErr(""); setNote(""); setPayBusy(true);
    try {
      const resp = await payOnline(supabase, { kind: "topup", amount: amt, description: "Homely Wallet top-up" });
      const v = await verifyOnline(supabase, resp);
      if (v.status === "paid") setNote(`${fmtRs(amt)} added to your Homely Wallet. Thank you!`);
      else if (v.status === "refunded") setErr(`That top-up couldn't be added, so your ${fmtRs(amt)} has been refunded (5–7 working days).`);
      else setNote(`Thanks! Your ${fmtRs(amt)} payment is being confirmed. It shows here in a few minutes.`);
      await load();
    } catch (e) {
      if (e.code !== RZP_CANCELLED) setErr(errMsg(e));
    }
    setPayBusy(false);
  };

  const onPaid = async () => {
    const { error } = await supabase.rpc("my_wallet_topup", { p_amount: paying.amount, p_ref: paying.ref });
    if (error) throw error;
    setPaying(null);
    setNote(`Thanks! We're checking your ${fmtRs(paying.amount)}. It shows in your balance once confirmed, usually within a few minutes.`);
    load();
  };

  return (
    <div>
      {paying && (
        <UpiPayScreen info={info} amount={paying.amount} refCode={paying.ref} title="Homely Wallet top-up" wide={wide}
          onPaid={onPaid} onCancel={() => setPaying(null)} />
      )}
      {err && <div style={{ background: P.redBg, color: P.red, borderRadius: 10, padding: "9px 11px", fontSize: 13, marginBottom: 12 }}>{err} <button type="button" onClick={load} style={{ border: "none", background: "none", color: P.red, fontWeight: 800, textDecoration: "underline", cursor: "pointer", fontFamily: "inherit" }}>Try again</button></div>}

      <div style={{ background: "linear-gradient(135deg,#4A2C1F,#7A4A2A)", color: "#fff", borderRadius: 18, padding: "18px 18px 16px", marginBottom: 16 }}>
        <div style={{ fontSize: 12, opacity: 0.8, fontWeight: 700, letterSpacing: 0.6, textTransform: "uppercase" }}>Balance</div>
        <div style={{ fontFamily: SERIF, fontWeight: 800, fontSize: 38, margin: "2px 0" }}>{w ? fmtRs(bal) : "…"}</div>
        <div style={{ fontSize: 13, opacity: 0.88 }}>
          {pending.length > 0 ? `${fmtRs(pending.reduce((s, e) => s + Number(e.amount), 0))} being checked` : bal > 0 ? "Pick “Homely Wallet” at checkout to pay in one tap." : "Add money once, then order in one tap."}
        </div>
      </div>

      {note && <div style={{ background: P.greenBg, border: "1px solid #B9DCCB", color: P.green, borderRadius: 12, padding: "10px 12px", fontSize: 13.5, marginBottom: 14, lineHeight: 1.45 }}>✓ {note}</div>}
      {w && bal > 0 && bal < 100 && <div style={{ background: P.amberBg, border: "1px solid #F3D98B", color: P.amber, borderRadius: 12, padding: "10px 12px", fontSize: 13.5, marginBottom: 14 }}>Wallet low: {fmtRs(bal)} left. Top up to keep ordering in one tap.</div>}

      <div style={{ fontSize: 11.5, fontWeight: 800, letterSpacing: 0.8, textTransform: "uppercase", color: P.inkMid, margin: "4px 0 8px" }}>Add money</div>
      <div style={{ display: "grid", gridTemplateColumns: `repeat(${Math.max(1, topups.length)}, 1fr)`, gap: 8, marginBottom: 10 }}>
        {topups.map(t => {
          const on = sel && t.amount === sel.amount;
          return (
            <button key={t.amount} type="button" onClick={() => setAmount(t.amount)} aria-pressed={on}
              style={{ border: `1.5px solid ${on ? P.orange : P.border}`, background: on ? "#FFF8F0" : "#fff", borderRadius: 12, padding: "11px 4px", fontFamily: "inherit", cursor: "pointer" }}>
              <b style={{ display: "block", fontSize: 16, color: P.ink }}>{fmtRs(t.amount)}</b>
              <small style={{ display: "block", fontSize: 11, fontWeight: 800, color: P.green, marginTop: 2, minHeight: 14 }}>{t.bonus > 0 ? `+${fmtRs(t.bonus)} extra` : ""}</small>
            </button>
          );
        })}
      </div>
      {sel && (
        <button type="button" disabled={payBusy}
          onClick={() => { if (online) topUpOnline(sel.amount); else { setNote(""); setPaying({ amount: sel.amount, ref: newTopupRef() }); } }}
          style={{ display: "block", width: "100%", border: "none", borderRadius: 12, padding: 14, background: P.orange, color: "#fff", fontFamily: "inherit", fontWeight: 800, fontSize: 15.5, cursor: payBusy ? "wait" : "pointer", opacity: payBusy ? 0.7 : 1, boxShadow: "0 4px 12px rgba(232,120,26,.3)" }}>
          {payBusy ? "Opening payment…" : `Add ${fmtRs(sel.amount)} ${online ? "online" : "via UPI"}${sel.bonus > 0 ? ` · get ${fmtRs(sel.amount + sel.bonus)}` : ""}`}
        </button>
      )}
      <div style={{ fontSize: 12, color: P.inkLight, marginTop: 8, lineHeight: 1.45 }}>
        {online ? "Pay by UPI, card or net banking (secure payment by Razorpay). The money shows in your balance straight away." : "Your balance goes up once we've checked the payment."} Wallet money is used only for Homely orders.
      </div>

      {pl && pl.reason === "ok" && (
        <div style={{ marginTop: 16, background: P.blueBg, border: "1px solid #B6D2F2", color: P.blue, borderRadius: 12, padding: "10px 12px", fontSize: 13.5, lineHeight: 1.45 }}>
          <b>Pay later is on for you.</b> {fmtRs(pl.due)} due · limit {fmtRs(pl.limit)}.
        </div>
      )}

      <div style={{ fontSize: 11.5, fontWeight: 800, letterSpacing: 0.8, textTransform: "uppercase", color: P.inkMid, margin: "20px 0 8px" }}>History</div>
      <div style={{ background: "#fff", border: `1px solid ${P.border}`, borderRadius: 14, padding: "2px 14px" }}>
        {!w ? <div style={{ padding: 14, color: P.inkMid, fontSize: 13 }}>Loading…</div>
          : entries.length === 0 ? <div style={{ padding: 14, color: P.inkMid, fontSize: 13 }}>Nothing yet.</div>
          : entries.map((e, i) => {
            const amt = Number(e.amount);
            return (
              <div key={e.id} style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10, padding: "10px 0", borderBottom: i === entries.length - 1 ? "none" : `1px dashed ${P.border}`, fontSize: 13.5 }}>
                <div style={{ minWidth: 0 }}>
                  <div style={{ color: P.ink, fontWeight: 600 }}>{KIND_LABEL[e.kind] || e.kind}{e.orderId ? ` #${String(e.orderId).slice(-6).toUpperCase()}` : ""}</div>
                  <div style={{ fontSize: 11.5, color: P.inkLight }}>
                    {new Date(e.date).toLocaleString("en-IN", { day: "numeric", month: "short", hour: "numeric", minute: "2-digit", timeZone: "Asia/Kolkata" })}
                    {e.status === "pending" ? " · being checked" : e.status === "rejected" ? " · payment not found" : ""}
                  </div>
                </div>
                {e.status === "pending" ? <span style={{ fontSize: 10.5, fontWeight: 800, color: P.orangeDeep, background: P.orangeBg, borderRadius: 20, padding: "2px 8px" }}>PENDING</span>
                  : e.status === "rejected" ? <span style={{ fontSize: 13, fontWeight: 800, color: P.inkLight, textDecoration: "line-through" }}>{fmtRs(amt)}</span>
                  : <span style={{ fontWeight: 800, color: amt >= 0 ? P.green : P.ink, whiteSpace: "nowrap" }}>{amt >= 0 ? "+" : "−"}{fmtRs(Math.abs(amt))}</span>}
              </div>
            );
          })}
      </div>
    </div>
  );
}

// ─────────────────────────────────────────────
// OWNER — Orders tab: payments to check (UPI orders + Wallet top-ups)
// ─────────────────────────────────────────────
// toCheckOrders (optional): every UPI order still waiting for a check, from any
// day — given by the dashboard so older ones don't drop off after midnight.
// onChanged: tells the dashboard to refresh its count after a top-up check.
export function OwnerPaymentsStrip({ supabase, orders, toCheckOrders, onSetPayment, onChanged, C }) {
  const [wallet, setWallet] = useState(null);
  const [busy, setBusy] = useState("");
  const [err, setErr] = useState("");
  const [last, setLast] = useState(null); // { id, name, label } — the order just marked, for Undo
  const load = useCallback(async () => {
    const { data, error } = await supabase.rpc("staff_wallet_overview");
    if (!error) setWallet(data);
  }, [supabase]);
  useEffect(() => {
    load();
    const t = setInterval(() => { if (!document.hidden) load(); }, 20000);
    const onVis = () => { if (!document.hidden) load(); };
    document.addEventListener("visibilitychange", onVis);
    return () => { clearInterval(t); document.removeEventListener("visibilitychange", onVis); };
  }, [load]);
  // Razorpay: every 3 min, mark paid the online payments whose customer closed the
  // app before we heard back, and refund paid orders that were rejected / never placed.
  const payInfo = usePaymentsInfo(supabase);
  const online = isOnlineGateway(payInfo);
  useEffect(() => {
    if (!online) return;
    let alive = true;
    const run = async () => {
      if (document.hidden) return;
      try {
        const r = await reconcileOnline(supabase);
        if (alive && r.changed > 0) { load(); if (onChanged) onChanged(); }
      } catch (e) { console.warn("[razorpay reconcile]", e.message); }
    };
    run();
    const t = setInterval(run, 3 * 60 * 1000);
    return () => { alive = false; clearInterval(t); };
  }, [online, supabase]); // eslint-disable-line react-hooks/exhaustive-deps

  const live = (orders || []).filter(o => o.status !== "rejected");
  const sum = (f) => live.filter(f).reduce((s, o) => s + (Number(o.total) || 0), 0);
  const waiting = (toCheckOrders || live.filter(o => payStatusOf(o) === "to_check"))
    .slice().sort((a, b) => new Date(a.createdAt) - new Date(b.createdAt));
  const toCheck = waiting.filter(o => o.payMethod !== "cash");
  const toCollect = waiting.filter(o => o.payMethod === "cash");
  const toCheckSum = toCheck.reduce((s, o) => s + (Number(o.total) || 0), 0);
  const toCollectSum = toCollect.reduce((s, o) => s + (Number(o.total) || 0), 0);
  const pendingTopups = wallet?.pending || [];
  const topupSum = pendingTopups.reduce((s, t) => s + (Number(t.amount) || 0), 0);
  if (!live.some(o => o.payMethod) && pendingTopups.length === 0 && waiting.length === 0) return null;
  const todayKey = new Date().toDateString();
  const whenText = (d) => {
    const dt = new Date(d);
    const time = dt.toLocaleTimeString("en-IN", { hour: "numeric", minute: "2-digit" });
    return dt.toDateString() === todayKey ? time : `${dt.toLocaleDateString("en-IN", { day: "numeric", month: "short" })}, ${time}`;
  };
  const isOld = (o) => new Date(o.createdAt).toDateString() !== todayKey;
  const olderCount = toCheck.filter(isOld).length;
  const olderCash = toCollect.filter(isOld).length;
  const statusText = (o) => o.status === "delivered" ? " · delivered" : o.status ? ` · ${o.status}` : "";

  const act = async (key, fn) => {
    setErr(""); setBusy(key);
    try { await fn(); } catch (e) { setErr(errMsg(e)); }
    setBusy("");
  };
  const checkTopup = (id, ok) => act(id, async () => {
    const { error } = await supabase.rpc("staff_wallet_check", { p_id: id, p_ok: ok });
    if (error) throw error;
    await load();
    if (onChanged) onChanged();
  });

  const pill = (t, col, bg) => <span style={{ fontSize: 11.5, fontWeight: 800, color: col, background: bg, borderRadius: 20, padding: "4px 10px", whiteSpace: "nowrap" }}>{t}</span>;
  const btn = (label, onClick, tone, key) => (
    <button type="button" disabled={!!busy} onClick={onClick}
      style={{ border: tone === "ok" ? "none" : `1.5px solid #F0B8B0`, background: tone === "ok" ? P.green : "#fff", color: tone === "ok" ? "#fff" : P.red, borderRadius: 9, padding: "7px 11px", fontWeight: 800, fontSize: 12.5, cursor: busy ? "wait" : "pointer", fontFamily: "inherit", opacity: busy && busy !== key ? 0.6 : 1 }}>{label}</button>
  );
  const row = (key, title, sub, amount, buttons) => (
    <div key={key} style={{ display: "flex", alignItems: "center", gap: 10, padding: "10px 0", borderTop: `1px solid ${C.border}` }}>
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ fontSize: 13.5, fontWeight: 800, color: C.ink }}>{title} <span style={{ color: C.saffron }}>{fmtRs(amount)}</span></div>
        <div style={{ fontSize: 11.5, color: C.inkMid }}>{sub}</div>
      </div>
      <div style={{ display: "flex", gap: 6, flexShrink: 0 }}>{buttons}</div>
    </div>
  );

  return (
    <div className="ht-card" style={{ padding: "12px 14px", marginBottom: 16 }}>
      <div style={{ display: "flex", flexWrap: "wrap", gap: 6, alignItems: "center" }}>
        <span style={{ fontSize: 13, fontWeight: 800, color: C.ink, marginRight: 4 }}>💳 Payments today</span>
        {pill(`Paid ${fmtRs(sum(o => payStatusOf(o) === "paid"))}`, P.green, P.greenBg)}
        {pill(`UPI to check ${fmtRs(toCheckSum + topupSum)}`, P.orangeDeep, P.orangeBg)}
        {pill(`Cash to collect ${fmtRs(toCollectSum)}`, "#7A5A00", "#FFF3CD")}
        {pill(`Pay later ${fmtRs(sum(o => payStatusOf(o) === "later"))}`, P.blue, P.blueBg)}
        {pill(`Not paid ${fmtRs(sum(o => payStatusOf(o) === "unpaid"))}`, P.red, P.redBg)}
      </div>
      {err && <div style={{ color: C.red, fontSize: 12.5, marginTop: 8 }}>{err}</div>}
      {last && (
        <div style={{ display: "flex", alignItems: "center", gap: 8, marginTop: 10, background: P.cream || "#FBF6EE", borderRadius: 9, padding: "7px 10px", fontSize: 12.5, color: C.inkMid }}>
          <span style={{ flex: 1, minWidth: 0 }}>{last.label}</span>
          <button type="button" disabled={!!busy} onClick={() => act(last.id, async () => { await onSetPayment(last.id, "to_check"); setLast(null); })}
            style={{ border: "none", background: "none", color: P.orange, fontWeight: 800, fontSize: 12.5, cursor: "pointer", fontFamily: "inherit", padding: 0 }}>Undo</button>
          <button type="button" aria-label="Close" onClick={() => setLast(null)}
            style={{ border: "none", background: "none", color: C.inkMid, fontSize: 14, cursor: "pointer", fontFamily: "inherit", padding: "0 2px" }}>✕</button>
        </div>
      )}
      {toCollect.length > 0 && (
        <div style={{ marginTop: 10 }}>
          <div style={{ fontSize: 11, fontWeight: 800, color: C.inkMid, textTransform: "uppercase", letterSpacing: 0.6, marginBottom: 2 }}>💵 Collect cash ({toCollect.length})</div>
          {olderCash > 0 && (
            <div style={{ fontSize: 12, color: P.red, background: P.redBg, borderRadius: 8, padding: "6px 9px", margin: "6px 0 4px", lineHeight: 1.4 }}>
              {olderCash} from earlier days still not marked. Please mark {olderCash === 1 ? "it" : "them"}, so unpaid cash shows up in Credit.
            </div>
          )}
          {toCollect.map(o => row(o.id, `${o.customerName || "Customer"} · ${o.tower || ""}-${o.flat || ""}`,
            `Cash · ${whenText(o.createdAt)}${statusText(o)}`, o.total, [
              btn("Not collected", () => act(o.id, async () => { await onSetPayment(o.id, "unpaid"); setLast({ id: o.id, label: `${o.customerName || "Order"} ${fmtRs(o.total)} cash not collected: goes to Credit.` }); }), "no", o.id),
              btn("Collected", () => act(o.id, async () => { await onSetPayment(o.id, "paid"); setLast({ id: o.id, label: `✓ ${o.customerName || "Order"} ${fmtRs(o.total)} cash collected.` }); }), "ok", o.id),
            ]))}
        </div>
      )}
      {(toCheck.length > 0 || pendingTopups.length > 0) && (
        <div style={{ marginTop: 10 }}>
          <div style={{ fontSize: 11, fontWeight: 800, color: C.inkMid, textTransform: "uppercase", letterSpacing: 0.6, marginBottom: 2 }}>📱 UPI: check in your UPI app, then tap</div>
          {olderCount > 0 && (
            <div style={{ fontSize: 12, color: P.red, background: P.redBg, borderRadius: 8, padding: "6px 9px", margin: "6px 0 4px", lineHeight: 1.4 }}>
              {olderCount} from earlier days still not checked. Unchecked orders never show up in Credit, so please clear them.
            </div>
          )}
          {toCheck.map(o => row(o.id, `${o.customerName || "Customer"} · ${o.tower || ""}-${o.flat || ""}`,
            `Order ${orderPayRef(o.id)} · ${whenText(o.createdAt)}${o.status === "delivered" ? " · delivered" : ""}`, o.total, [
              btn("Not received", () => act(o.id, async () => { await onSetPayment(o.id, "unpaid"); setLast({ id: o.id, label: `${o.customerName || "Order"} ${fmtRs(o.total)} marked not received.` }); }), "no", o.id),
              btn("Mark paid", () => act(o.id, async () => { await onSetPayment(o.id, "paid"); setLast({ id: o.id, label: `✓ ${o.customerName || "Order"} ${fmtRs(o.total)} marked paid.` }); }), "ok", o.id),
            ]))}
          {pendingTopups.map(t => row(t.id, `Wallet top-up · ${t.name || t.phone}${t.tower ? ` · ${t.tower}-${t.flat || ""}` : ""}`,
            `${t.ref} · ${new Date(t.date).toLocaleString("en-IN", { day: "numeric", month: "short", hour: "numeric", minute: "2-digit" })}${Number(t.bonus) > 0 ? ` · +${fmtRs(t.bonus)} bonus when confirmed` : ""}`, t.amount, [
              btn("Not received", () => checkTopup(t.id, false), "no", t.id),
              btn("Mark paid", () => checkTopup(t.id, true), "ok", t.id),
            ]))}
        </div>
      )}
    </div>
  );
}

// "Last payment pending": the customer has an earlier UPI or cash order marked
// not received / not collected, still owes money, and has ordered again.
// flags: { [phone]: { due, orders: [{ id, method, total, date, created_at }] } } from staff_payments_to_check.
export function payFlagFor(flags, order) {
  if (!flags || !order || order.status === "rejected") return null;
  const f = flags[order.phone];
  if (!f) return null;
  const t = new Date(order.createdAt).getTime();
  const prior = (f.orders || []).filter(u => u.id !== order.id && new Date(u.created_at).getTime() < t);
  return prior.length ? { due: Number(f.due) || 0, orders: prior } : null;
}
export const PAY_FLAG_RED = "#7A1E1E";
export function PayPendingBand({ flag, onMarkPaid, style }) {
  const [busy, setBusy] = useState("");
  const [err, setErr] = useState("");
  if (!flag) return null;
  const day = (u) => new Date(u.created_at).toLocaleDateString("en-IN", { weekday: "short", day: "numeric", month: "short" });
  const mark = async (id) => {
    setErr(""); setBusy(id);
    try { await onMarkPaid(id); } catch (e) { setErr(errMsg(e)); }
    setBusy("");
  };
  return (
    <div style={{ background: PAY_FLAG_RED, color: "#fff", padding: "8px 12px", fontSize: 12.5, lineHeight: 1.4, ...style }}>
      <div style={{ fontWeight: 800 }}>⚠ LAST PAYMENT PENDING · {fmtRs(flag.due)} due</div>
      {flag.orders.map(u => (
        <div key={u.id} style={{ fontSize: 11.5, opacity: 0.92, marginTop: 1 }}>
          {u.method === "cash" ? "Cash" : "UPI"} {fmtRs(u.total)} {u.method === "cash" ? "not collected" : "not received"} ({day(u)})
          {onMarkPaid && (
            <button type="button" disabled={!!busy} onClick={() => mark(u.id)}
              style={{ border: "none", background: "none", color: "#FFD08A", fontWeight: 800, fontSize: 11.5, textDecoration: "underline", cursor: busy ? "wait" : "pointer", fontFamily: "inherit", padding: 0, marginLeft: 8 }}>
              {busy === u.id ? "…" : "Mark paid"}
            </button>
          )}
        </div>
      ))}
      {err && <div style={{ fontSize: 11.5, color: "#FFD0D0", marginTop: 3 }}>{err}</div>}
    </div>
  );
}

// Order card: badge + buttons
export function OrderCardPayment({ order, onSetPayment }) {
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState("");
  const [undoTo, setUndoTo] = useState(null); // status to go back to after a tap here
  const st = payStatusOf(order);
  if (!st) return null;
  const run = async (s, isUndo) => {
    setErr(""); setBusy(true);
    const prev = st;
    try { await onSetPayment(order.id, s); setUndoTo(isUndo ? null : prev); } catch (e) { setErr(errMsg(e)); }
    setBusy(false);
  };
  const canMark = order.payMethod !== "wallet" && order.payMethod !== "free" && order.status !== "rejected";
  if (order.payMethod === "cash" && canMark) {
    // Cash: "Collect cash" stays until someone taps Collected / Not collected (Undo goes back).
    const big = (label, s, tone) => (
      <button type="button" disabled={busy} onClick={() => run(s)}
        style={{ flex: 1, border: tone === "ok" ? "none" : "1.5px solid #E9B4AE", background: tone === "ok" ? P.green : "#fff", color: tone === "ok" ? "#fff" : P.red, borderRadius: 9, padding: "9px 6px", fontWeight: 800, fontSize: 13, cursor: busy ? "wait" : "pointer", fontFamily: "inherit" }}>{label}</button>
    );
    const undo = (
      <button type="button" disabled={busy} onClick={() => run("to_check", true)}
        style={{ float: "right", border: "none", background: "none", color: P.inkMid, fontWeight: 800, fontSize: 12, textDecoration: "underline", cursor: busy ? "wait" : "pointer", fontFamily: "inherit", padding: 0, marginLeft: 8 }}>Undo</button>
    );
    const wrap = (bg, border, color, children) => (
      <div style={{ background: bg, border, color, borderRadius: 10, padding: "9px 10px", fontSize: 12.5, marginBottom: 10 }}>
        {children}
        {err && <div style={{ fontSize: 11.5, color: P.red, marginTop: 6 }}>{err}</div>}
      </div>
    );
    if (st === "paid") return wrap(P.greenBg, "none", P.green, <>{undo}<b>💵 Cash {fmtRs(order.total)} collected</b></>);
    if (st === "unpaid") return wrap(P.redBg, "none", P.red, <>{undo}<b>💵 Cash not collected · {fmtRs(order.total)} {order.status === "delivered" ? "moved to Credit" : "goes to Credit on delivery"}</b></>);
    return wrap("#FFF8E1", "1.5px solid #EFD27A", "#5C4600", <>
      💵 <b>Collect {fmtRs(order.total)} cash</b>
      <div style={{ display: "flex", gap: 6, marginTop: 8 }}>{big("✓ Collected", "paid", "ok")}{big("✗ Not collected", "unpaid", "no")}</div>
    </>);
  }
  const b = (label, s, tone) => (
    <button type="button" disabled={busy} onClick={() => run(s)}
      style={{ border: tone === "ok" ? "none" : "1.5px solid #F0B8B0", background: tone === "ok" ? P.green : "#fff", color: tone === "ok" ? "#fff" : P.red, borderRadius: 8, padding: "5px 10px", fontWeight: 800, fontSize: 11.5, cursor: busy ? "wait" : "pointer", fontFamily: "inherit" }}>{label}</button>
  );
  return (
    <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap", marginBottom: 10 }}>
      <PayBadge order={order} />
      {canMark && (st === "to_check" || st === "unpaid") && b("Mark paid", "paid", "ok")}
      {canMark && st === "to_check" && b("Not received", "unpaid", "no")}
      {canMark && st === "later" && b("Paid now", "paid", "ok")}
      {canMark && undoTo && undoTo !== st && (
        <button type="button" disabled={busy} onClick={() => run(undoTo, true)}
          style={{ border: "none", background: "none", color: P.orange, fontWeight: 800, fontSize: 11.5, cursor: busy ? "wait" : "pointer", fontFamily: "inherit", padding: "5px 4px" }}>Undo</button>
      )}
      {err && <span style={{ fontSize: 11.5, color: P.red }}>{err}</span>}
    </div>
  );
}

// ─────────────────────────────────────────────
// OWNER — Payments tab: who may pay later + Wallet balances
// ─────────────────────────────────────────────
export function OwnerPaymentsCenter({ supabase, C }) {
  const info = usePaymentsInfo(supabase);
  const [list, setList] = useState(null);
  const [wallet, setWallet] = useState(null);
  const [err, setErr] = useState("");
  const [busy, setBusy] = useState(false);
  const [edit, setEdit] = useState({}); // phone → limit text
  const [add, setAdd] = useState({ phone: "", limit: "500" });
  const [adj, setAdj] = useState({ phone: "", amount: "", note: "" });
  const [adjMsg, setAdjMsg] = useState("");
  // 🗑 on a row: { kind: "pl" | "wallet", phone, name } waiting for "Remove"; or a note why it can't
  const [confirm, setConfirm] = useState(null);
  const [showHidden, setShowHidden] = useState(false);

  const load = useCallback(async () => {
    setErr("");
    const [a, b] = await Promise.all([supabase.rpc("staff_pay_later_list"), supabase.rpc("staff_wallet_overview")]);
    if (a.error || b.error) setErr(errMsg(a.error || b.error));
    if (!a.error) setList(a.data || []);
    if (!b.error) setWallet(b.data);
  }, [supabase]);
  useEffect(() => { load(); }, [load]);

  const setPL = async (phone, enabled, limit) => {
    setErr(""); setBusy(true);
    const { data, error } = await supabase.rpc("staff_pay_later_set", { p_phone: phone, p_enabled: enabled, p_limit: Number(limit) });
    if (error) setErr(errMsg(error)); else setList(data || []);
    setBusy(false);
  };
  const addPL = async () => {
    const phone = add.phone.replace(/\D/g, "").slice(-10);
    if (!/^\d{10}$/.test(phone)) { setErr("Enter a 10-digit phone number"); return; }
    await setPL(phone, true, add.limit || 500);
    setAdd({ phone: "", limit: "500" });
  };
  const doAdjust = async () => {
    setAdjMsg(""); setErr("");
    const phone = adj.phone.replace(/\D/g, "").slice(-10);
    const amount = Number(adj.amount);
    if (!/^\d{10}$/.test(phone) || !amount) { setErr("Enter a 10-digit phone and an amount (use − to take money out)"); return; }
    setBusy(true);
    const { data, error } = await supabase.rpc("staff_wallet_adjust", { p_phone: phone, p_amount: amount, p_note: adj.note });
    setBusy(false);
    if (error) { setErr(errMsg(error)); return; }
    setAdjMsg(`Done. New balance for ${phone}: ${fmtRs(data?.balance)}`);
    setAdj({ phone: "", amount: "", note: "" });
    load();
  };

  const doRemove = async () => {
    if (!confirm) return;
    setErr(""); setBusy(true);
    const { data, error } = confirm.kind === "pl"
      ? await supabase.rpc("staff_pay_later_remove", { p_phone: confirm.phone })
      : await supabase.rpc("staff_wallet_hide", { p_phone: confirm.phone, p_hide: true });
    setBusy(false);
    if (error) { setErr(errMsg(error)); return; }
    if (confirm.kind === "pl") setList(data || []); else setWallet(data);
    setConfirm(null);
  };
  const unhide = async (phone) => {
    setErr(""); setBusy(true);
    const { data, error } = await supabase.rpc("staff_wallet_hide", { p_phone: phone, p_hide: false });
    setBusy(false);
    if (error) setErr(errMsg(error)); else setWallet(data);
  };
  const binBtn = (onClick, label, dim) => (
    <button type="button" disabled={busy} onClick={onClick} aria-label={label} title={label}
      style={{ flex: "0 0 30px", width: 30, height: 30, borderRadius: 8, border: `1.5px solid ${dim ? C.border : "#F0B8B0"}`, background: "#fff", color: dim ? "#CFC4B4" : C.red, fontSize: 14, cursor: busy ? "wait" : "pointer", padding: 0, display: "flex", alignItems: "center", justifyContent: "center" }}>🗑</button>
  );
  const confirmBox = (text, isNote) => (
    <div style={{ background: isNote ? P.amberBg : C.redLight, color: isNote ? P.amber : C.red, borderRadius: 10, padding: "10px 12px", margin: "2px 0 10px", fontSize: 12.5, lineHeight: 1.45 }}>
      {text}
      <div style={{ display: "flex", gap: 8, marginTop: 8 }}>
        {!isNote && <button type="button" disabled={busy} onClick={doRemove} style={{ border: "none", background: C.red, color: "#fff", borderRadius: 8, padding: "7px 12px", fontFamily: "inherit", fontWeight: 800, fontSize: 12.5, cursor: busy ? "wait" : "pointer" }}>{busy ? "Removing…" : "Remove"}</button>}
        <button type="button" onClick={() => setConfirm(null)} style={{ border: `1px solid ${C.border}`, background: "#fff", color: C.inkMid, borderRadius: 8, padding: "7px 12px", fontFamily: "inherit", fontWeight: 800, fontSize: 12.5, cursor: "pointer" }}>{isNote ? "OK" : "Cancel"}</button>
      </div>
    </div>
  );
  const allBalances = wallet?.balances || [];
  const hiddenCount = allBalances.filter(b => b.hidden).length;
  const shownBalances = allBalances.filter(b => showHidden || !b.hidden);

  const input = { border: `1px solid ${C.border}`, borderRadius: 8, padding: "8px 10px", fontSize: 13, fontFamily: "inherit", minWidth: 0 };
  const h = { fontSize: 15, fontWeight: 800, color: C.ink, margin: "22px 0 4px" };
  const sub = { fontSize: 12, color: C.inkMid, marginBottom: 10, lineHeight: 1.45 };

  return (
    <div style={{ padding: "16px 0" }}>
      {info && (
        <div className="ht-card" style={{ padding: "12px 14px", fontSize: 12.5, color: C.inkMid, lineHeight: 1.6 }}>
          UPI ID <b style={{ color: C.ink }}>{info.upiId}</b> · Pay-now starts <b style={{ color: C.ink }}>{fmtDay(info.startDate)}</b>
          {info.strict ? " (on)" : info.payLater === false ? "" : ` — until then everyone can still pick Pay later`}
          {info.payLater === false && <> · <b style={{ color: P.red }}>Pay later is stopped for everyone</b> (the list below is kept for later)</>} · Top-ups {(info.topups || []).map(t => `${fmtRs(t.amount)}${Number(t.bonus) ? ` +${fmtRs(t.bonus)}` : ""}`).join(", ")}
        </div>
      )}
      {err && <div style={{ background: C.redLight, color: C.red, borderRadius: 8, padding: "8px 10px", fontSize: 12.5, marginTop: 10 }}>{err}</div>}

      <div style={h}>🕒 Pay later customers</div>
      <div style={sub}>From {info ? fmtDay(info.startDate) : "the start date"}, only these customers see “Pay later” at checkout (signed in to My Homely), up to their limit. Everyone else pays by UPI or Wallet. Old dues stay in the Credit tab.</div>
      <div className="ht-card" style={{ padding: "4px 14px" }}>
        {!list ? <div style={{ padding: 12, fontSize: 13, color: C.inkMid }}>Loading…</div>
          : list.length === 0 ? <div style={{ padding: 12, fontSize: 13, color: C.inkMid }}>No one yet.</div>
          : list.map(r => (
            <Fragment key={r.phone}>
            <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "10px 0", borderBottom: `1px solid ${C.border}`, flexWrap: "wrap" }}>
              <div style={{ flex: "1 1 160px", minWidth: 0 }}>
                <div style={{ fontSize: 13.5, fontWeight: 800, color: C.ink }}>{r.name || r.phone}{r.tower ? ` · ${r.tower}-${r.flat || ""}` : ""}</div>
                <div style={{ fontSize: 11.5, color: C.inkMid }}>{r.phone} · due now <b style={{ color: Number(r.due) > Number(r.limit) ? C.red : C.ink }}>{fmtRs(r.due)}</b></div>
              </div>
              <label style={{ fontSize: 12, color: C.inkMid, display: "flex", alignItems: "center", gap: 4 }}>Limit ₹
                <input style={{ ...input, width: 76 }} inputMode="numeric" value={edit[r.phone] ?? String(Math.round(r.limit))}
                  onChange={e => setEdit(p => ({ ...p, [r.phone]: e.target.value.replace(/\D/g, "") }))} />
              </label>
              {edit[r.phone] !== undefined && Number(edit[r.phone]) !== Number(r.limit) && (
                <button type="button" className="ht-btn btn-primary btn-sm" disabled={busy} onClick={async () => { await setPL(r.phone, r.enabled, edit[r.phone] || 0); setEdit(p => { const n = { ...p }; delete n[r.phone]; return n; }); }}>Save</button>
              )}
              <button type="button" disabled={busy} onClick={() => setPL(r.phone, !r.enabled, r.limit)} aria-label={r.enabled ? "Turn pay later off" : "Turn pay later on"}
                style={{ position: "relative", width: 44, height: 24, borderRadius: 12, border: "none", background: r.enabled ? "#4CAF50" : "#CFC4B4", cursor: "pointer", padding: 0, flexShrink: 0 }}>
                <span style={{ position: "absolute", top: 2, left: r.enabled ? 22 : 2, width: 20, height: 20, borderRadius: "50%", background: "#fff", transition: "left .15s" }} />
              </button>
              {binBtn(() => setConfirm({ kind: "pl", phone: r.phone, name: r.name || r.phone }), `Remove ${r.name || r.phone} from Pay later`)}
            </div>
            {confirm && confirm.kind === "pl" && confirm.phone === r.phone && confirmBox(
              <>Remove <b>{confirm.name}</b> from Pay later? They won't see Pay later at checkout.{Number(r.due) > 0 ? ` Their ${fmtRs(r.due)} due stays in Credit.` : " Any dues stay in Credit."}</>)}
            </Fragment>
          ))}
        <div style={{ display: "flex", gap: 8, padding: "12px 0", flexWrap: "wrap", alignItems: "center" }}>
          <input style={{ ...input, flex: "1 1 140px" }} placeholder="Phone number" inputMode="numeric" value={add.phone} onChange={e => setAdd(p => ({ ...p, phone: e.target.value }))} />
          <label style={{ fontSize: 12, color: C.inkMid, display: "flex", alignItems: "center", gap: 4 }}>Limit ₹
            <input style={{ ...input, width: 76 }} inputMode="numeric" value={add.limit} onChange={e => setAdd(p => ({ ...p, limit: e.target.value.replace(/\D/g, "") }))} />
          </label>
          <button type="button" className="ht-btn btn-primary btn-sm" disabled={busy} onClick={addPL}>+ Allow pay later</button>
        </div>
      </div>

      <div style={h}>👛 Homely Wallets</div>
      <div style={sub}>Customers' prepaid balances. Top-ups waiting for a check also show in the list above.</div>
      <div className="ht-card" style={{ padding: "4px 14px" }}>
        {(wallet?.pending || []).map(t => (
          <div key={t.id} style={{ display: "flex", justifyContent: "space-between", gap: 8, padding: "9px 0", borderBottom: `1px solid ${C.border}`, fontSize: 13 }}>
            <span>⏳ {t.name || t.phone} · {t.ref}</span><b style={{ color: P.orangeDeep }}>{fmtRs(t.amount)} to check</b>
          </div>
        ))}
        {!wallet ? <div style={{ padding: 12, fontSize: 13, color: C.inkMid }}>Loading…</div>
          : allBalances.length === 0 ? <div style={{ padding: 12, fontSize: 13, color: C.inkMid }}>No Wallet money yet.</div>
          : shownBalances.length === 0 ? <div style={{ padding: 12, fontSize: 13, color: C.inkMid }}>No one to show. Everyone with ₹0 has been removed.</div>
          : shownBalances.map(b => {
            const bal = Number(b.balance) || 0;
            const name = b.name || b.phone;
            return (
              <Fragment key={b.phone}>
                <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "9px 0", borderBottom: `1px solid ${C.border}`, fontSize: 13, opacity: b.hidden ? 0.6 : 1 }}>
                  <span style={{ flex: 1, minWidth: 0 }}><b>{name}</b>{b.tower ? ` · ${b.tower}-${b.flat || ""}` : ""} <span style={{ color: C.inkLight }}>· {b.phone}</span>{b.hidden ? <span style={{ color: C.inkLight }}> · removed</span> : null}</span>
                  <b style={{ color: bal > 0 ? P.green : C.ink, whiteSpace: "nowrap" }}>{fmtRs(bal)}</b>
                  {b.hidden
                    ? <button type="button" disabled={busy} onClick={() => unhide(b.phone)} style={{ border: "none", background: "none", color: P.orange, fontWeight: 800, fontSize: 12, cursor: busy ? "wait" : "pointer", fontFamily: "inherit", padding: "0 2px" }}>Put back</button>
                    : binBtn(() => setConfirm({ kind: "wallet", phone: b.phone, name, bal }), bal !== 0 ? `${name} has ${fmtRs(bal)} — can't remove yet` : `Remove ${name} from this list`, bal !== 0)}
                </div>
                {confirm && confirm.kind === "wallet" && confirm.phone === b.phone && (bal !== 0
                  ? confirmBox(<><b>{name}</b> has {fmtRs(bal)} in their Wallet. Set it to ₹0 below first (for example after refunding them), then remove.</>, true)
                  : confirmBox(<>Remove <b>{name}</b> from this list? Their Wallet history is kept. If they add money again, they come back here.</>))}
              </Fragment>
            );
          })}
        {hiddenCount > 0 && (
          <button type="button" onClick={() => setShowHidden(s => !s)} style={{ border: "none", background: "none", color: P.orange, fontWeight: 800, fontSize: 12, cursor: "pointer", fontFamily: "inherit", padding: "10px 0 2px" }}>
            {showHidden ? "Hide removed" : `Show ${hiddenCount} removed`}
          </button>
        )}
        <div style={{ fontSize: 12, fontWeight: 800, color: C.inkMid, margin: "12px 0 6px" }}>Add or remove Wallet money by hand (e.g. cash top-up)</div>
        <div style={{ display: "flex", gap: 8, paddingBottom: 12, flexWrap: "wrap" }}>
          <input style={{ ...input, flex: "1 1 120px" }} placeholder="Phone" inputMode="numeric" value={adj.phone} onChange={e => setAdj(p => ({ ...p, phone: e.target.value }))} />
          <input style={{ ...input, width: 90 }} placeholder="₹ (−50)" value={adj.amount} onChange={e => setAdj(p => ({ ...p, amount: e.target.value.replace(/[^\d-]/g, "") }))} />
          <input style={{ ...input, flex: "2 1 140px" }} placeholder="Note (optional)" value={adj.note} onChange={e => setAdj(p => ({ ...p, note: e.target.value }))} />
          <button type="button" className="ht-btn btn-primary btn-sm" disabled={busy} onClick={doAdjust}>Save</button>
        </div>
        {adjMsg && <div style={{ fontSize: 12.5, color: P.green, paddingBottom: 12 }}>{adjMsg}</div>}
      </div>
    </div>
  );
}
