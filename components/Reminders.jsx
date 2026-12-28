import { useState, useEffect, useCallback, useRef } from "react";

// ─────────────────────────────────────────────────────────────
// DAILY WHATSAPP REMINDERS (inactive customers)
// One list, two senders: the home phone (RemindersTab) and Claude on the owner's
// laptop. The database works the list out fresh each time it is read, so it is
// always today's list, however many days nobody opened it.
// Nothing is sent from here: WhatsApp opens with the message typed and a person
// presses Send.
// ─────────────────────────────────────────────────────────────

const REASON = {
  ordered: "They have just ordered, so no reminder is needed.",
  done_today: "Already handled today.",
  recently_messaged: "They were messaged recently.",
  other_sender: "Claude is sending today's list, not the phone.",
  no_menu: "Today's menu is not published yet.",
  limit: "Today's limit is reached.",
  opted_out: "They are on the do-not-message list.",
  complaint: "They have an open complaint. Solve that first.",
  away: "They are away or a follow-up date is set.",
};
const HELD = [
  ["waiting", "for the next days"], ["recently_messaged", "messaged recently"], ["complaint", "open complaint"], ["ordered", "just ordered"],
  ["away", "away"], ["no_response", "no reply to 3 messages"], ["opted_out", "do not message"], ["bad_number", "wrong number"],
];
const MODES = [["phone", "📱 Home phone"], ["both", "🤝 Both"], ["claude", "💻 Claude laptop"]];
const istToday = () => new Date().toLocaleDateString("en-CA", { timeZone: "Asia/Kolkata" });
const dayLabel = (d) => new Date(d + "T00:00:00").toLocaleDateString("en-IN", { weekday: "short", day: "numeric", month: "short" });
const waLink = (p) => `https://wa.me/91${p.phone}?text=${encodeURIComponent(p.message || "")}`;

async function rpc(supabase, fn, args) {
  const { data, error } = await supabase.rpc(fn, args || {});
  if (error) throw new Error(error.message || "Request failed");
  return data;
}

// Today's list. Re-read every minute, when the screen comes back, and when the date changes.
function useReminders(supabase) {
  const [s, setS] = useState(null);
  const [err, setErr] = useState("");
  const at = useRef(0);
  const put = useCallback((d) => { at.current = Date.now(); setS(d); setErr(""); }, []);
  const load = useCallback(async () => {
    try { put(await rpc(supabase, "staff_reminders_today")); } catch (e) { setErr(e.message); }
  }, [supabase, put]);
  useEffect(() => {
    load();
    const tick = () => { if (!document.hidden) load(); };
    const t = setInterval(tick, 60000);
    document.addEventListener("visibilitychange", tick);
    return () => { clearInterval(t); document.removeEventListener("visibilitychange", tick); };
  }, [load]);
  const fresh = useCallback(() => s && s.date === istToday() && Date.now() - at.current < 150000, [s]);
  return { s, err, load, put, fresh };
}

function Box({ C, tone, children }) {
  const bg = tone === "warn" ? "#FFF8E6" : tone === "red" ? C.redLight : tone === "green" ? C.greenLight : C.cream;
  return <div style={{ background: bg, border: `1px solid ${C.border}`, borderRadius: 10, padding: "10px 12px", fontSize: 13, color: C.inkMid, lineHeight: 1.5, marginBottom: 10 }}>{children}</div>;
}
function MenuLine({ s }) {
  if (!s.menu.published) return "Today's menu is not published yet.";
  const at = new Date(s.menu.published_at).toLocaleTimeString("en-IN", { hour: "numeric", minute: "2-digit" });
  return `Menu published at ${at}${s.menu.main ? ` · ${s.menu.main}` : ""}`;
}

// ── home phone: one customer at a time ──
export function RemindersTab({ supabase, C }) {
  const { s, err, load, put, fresh } = useReminders(supabase);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState("");
  const [lastSent, setLastSent] = useState(null);

  if (!s) return <div style={{ padding: 28, textAlign: "center", color: C.inkMid, fontSize: 13 }}>{err ? <>{err} <button className="ht-btn btn-secondary btn-sm" onClick={load}>Try again</button></> : "Loading today's list…"}</div>;

  const opened = s.opened.filter(x => x.sender === "phone");
  const mine = s.items.filter(x => x.sender === "phone");
  const claude = s.items.filter(x => x.sender === "claude");
  const sent = s.sent.filter(x => x.sender === "phone");
  const total = sent.length + opened.length + mine.length;
  const cur = opened[0] || mine[0];
  const isOpen = !!opened[0];

  const act = async (p, action, okText) => {
    if (busy) return false;
    setBusy(true); setMsg("");
    let ok = false;
    try {
      const r = await rpc(supabase, "staff_reminder_act", { p_customer: p.id, p_action: action });
      ok = !!r.ok;
      setMsg(ok ? okText : (REASON[r.reason] || "This person can't be messaged now."));
      if (ok && action === "sent") setLastSent(p);
      if (ok && action === "undo") setLastSent(null);
    } catch (e) { setMsg("Could not save: " + e.message); }
    await load();
    setBusy(false);
    return ok;
  };
  // The link itself opens WhatsApp (popup blockers allow only a real tap). An old list is
  // refreshed first instead, so nobody is messaged from yesterday's list.
  const onOpen = (e) => {
    if (busy) { e.preventDefault(); return; }
    if (!fresh()) { e.preventDefault(); setMsg("List refreshed. Please tap again."); load(); return; }
    act(cur, "open", "Press Send in WhatsApp, come back and tap “I sent it”.");
  };
  const takeAll = async () => {
    setBusy(true); setMsg("");
    try { put(await rpc(supabase, "staff_reminder_mode", { p_mode: "phone", p_today_only: true })); setMsg("Claude's names are now on this phone, for today only."); }
    catch (e) { setMsg("Could not change: " + e.message); }
    setBusy(false);
  };

  return (
    <div style={{ paddingTop: 20, maxWidth: 480, margin: "0 auto" }}>
      <div style={{ display: "flex", justifyContent: "space-between", alignItems: "baseline", gap: 8 }}>
        <h2 style={{ fontSize: 18, fontWeight: 800, color: C.ink, margin: 0 }}>Send reminders</h2>
        <span style={{ fontSize: 13, color: C.inkMid }}>{dayLabel(s.date)}</span>
      </div>
      <p style={{ fontSize: 12.5, color: C.inkMid, margin: "4px 0 10px" }}><MenuLine s={s} /></p>
      {err && <Box C={C} tone="red">Not updated: {err}</Box>}
      {total > 0 && (
        <>
          <div style={{ fontSize: 13, fontWeight: 700, color: C.ink }}>{sent.length} of {total} sent</div>
          <div style={{ height: 6, background: C.border, borderRadius: 4, margin: "6px 0 14px" }}>
            <div style={{ height: 6, width: `${Math.round(sent.length / total * 100)}%`, background: C.green, borderRadius: 4 }} />
          </div>
        </>
      )}
      {s.menu.published && !s.menu.dinner && mine.length > 0 && !isOpen && <Box C={C} tone="warn">These messages use the menu published earlier today. If tonight's dinner is different, publish it first.</Box>}

      {cur ? (
        <div className="ht-card" style={{ padding: 16 }}>
          <div style={{ fontSize: 18, fontWeight: 800, color: C.ink }}>{cur.name || "(no name)"}</div>
          <div style={{ fontSize: 13, color: C.inkMid }}>{cur.tower || "Tower ?"} · {cur.days} days quiet{cur.orders ? ` · ${cur.orders} orders` : ""}</div>
          {cur.dish && <div style={{ display: "inline-block", marginTop: 8, padding: "3px 10px", borderRadius: 8, background: C.saffronLight, color: "#7a3a08", fontSize: 12, fontWeight: 700 }}>{cur.basis === "confirmed" ? "Favourite" : "Orders often"}: {cur.dish} · on today's menu</div>}
          <div style={{ background: C.greenLight, borderRadius: 10, padding: 12, margin: "12px 0", fontSize: 14, color: C.ink, whiteSpace: "pre-wrap", overflowWrap: "anywhere", lineHeight: 1.5 }}>{cur.message}</div>
          {isOpen ? (
            <>
              <button className="ht-btn btn-primary btn-full" disabled={busy} style={{ minHeight: 48 }} onClick={() => act(cur, "sent", "Saved. Next customer is ready.")}>✓ I sent it, next</button>
              <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8, marginTop: 8 }}>
                <a className="ht-btn btn-secondary" style={{ textDecoration: "none" }} href={waLink(cur)} target="_blank" rel="noreferrer">Open again</a>
                <button className="ht-btn btn-secondary" disabled={busy} onClick={() => act(cur, "release", "Put back on the list.")}>I didn't send it</button>
              </div>
            </>
          ) : (
            <a className="ht-btn btn-primary btn-full" style={{ minHeight: 48, textDecoration: "none", opacity: busy ? 0.6 : 1 }} href={waLink(cur)} target="_blank" rel="noreferrer" onClick={onOpen}>Open WhatsApp</a>
          )}
          <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8, marginTop: 8 }}>
            {!isOpen && <button className="ht-btn btn-secondary" disabled={busy} onClick={() => act(cur, "skip", "Skipped for today.")}>Skip today</button>}
            <button className="ht-btn btn-secondary" style={isOpen ? { gridColumn: "1 / -1" } : undefined} disabled={busy} onClick={() => { if (window.confirm(`${cur.name || "This customer"} is not on WhatsApp? They won't be listed again.`)) act(cur, "not_on_whatsapp", "Saved. They won't be listed again."); }}>Not on WhatsApp</button>
          </div>
          <button className="ht-btn btn-ghost btn-sm btn-full" style={{ marginTop: 6 }} disabled={busy} onClick={() => { if (window.confirm(`${cur.name || "This customer"} asked not to get messages? They won't be listed again.`)) act(cur, "asked_to_stop", "Saved. They won't be messaged again."); }}>Asked us to stop messages</button>
        </div>
      ) : (
        <div className="ht-card" style={{ padding: 24, textAlign: "center", color: C.inkMid, fontSize: 14, lineHeight: 1.6 }}>
          {!s.menu.published ? "Publish today's menu first. The list appears here by itself."
            : s.mode === "claude" ? "Claude is sending today's list from the laptop."
            : sent.length > 0 ? "🎉 All done for today. A new list comes tomorrow."
            : "Nobody needs a reminder today."}
        </div>
      )}
      <div aria-live="polite" style={{ minHeight: 20, fontSize: 13, color: C.ink, margin: "10px 0" }}>{msg}</div>
      {lastSent && !isOpen && sent.some(x => x.id === lastSent.id) && <button className="ht-btn btn-ghost btn-sm" disabled={busy} onClick={() => act(lastSent, "undo", "Undone. They are back on the list.")}>↩ Undo: {lastSent.name || "last one"} was not sent</button>}
      {!cur && claude.length > 0 && s.menu.published && (
        <Box C={C}>Claude has {claude.length} {claude.length === 1 ? "name" : "names"} left for today. If the laptop is off, send them from here.
          <div style={{ marginTop: 8 }}><button className="ht-btn btn-secondary btn-sm" disabled={busy} onClick={takeAll}>Send them from this phone</button></div></Box>
      )}
    </div>
  );
}

// ── owner: who sends, today's list, results (Customers → Reactivation) ──
export function RemindersOwnerCard({ supabase, C }) {
  const { s, err, load, put } = useReminders(supabase);
  const [res, setRes] = useState(null);
  const [show, setShow] = useState(false);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState("");
  const sentCount = s ? s.sent.length : 0;
  useEffect(() => { rpc(supabase, "staff_reminder_results").then(setRes).catch(() => setRes(null)); }, [supabase, sentCount]);
  if (!s) return <Box C={C} tone={err ? "red" : undefined}>{err ? <>Reminders: {err} <button className="ht-btn btn-secondary btn-sm" onClick={load}>Try again</button></> : "Loading today's reminders…"}</Box>;

  const setMode = async (m) => {
    setBusy(true); setMsg("");
    try { put(await rpc(supabase, "staff_reminder_mode", { p_mode: m, p_today_only: false })); setMsg("Saved. This stays until you change it."); }
    catch (e) { setMsg("Could not save: " + e.message); }
    setBusy(false);
  };
  const n = (k) => s.items.filter(x => x.sender === k).length;
  const held = HELD.filter(([k]) => s.held[k] > 0).map(([k, l]) => `${s.held[k]} ${l}`).join(" · ");
  return (
    <div className="ht-card" style={{ padding: 16, marginBottom: 12 }}>
      <div style={{ display: "flex", justifyContent: "space-between", alignItems: "baseline", gap: 8, flexWrap: "wrap" }}>
        <h3 style={{ fontSize: 15, fontWeight: 800, color: C.ink, margin: 0 }}>Today's reminders · {dayLabel(s.date)}</h3>
        <span style={{ fontSize: 12, color: C.inkMid }}><MenuLine s={s} /></span>
      </div>
      <p style={{ fontSize: 12.5, color: C.inkMid, margin: "6px 0 12px", lineHeight: 1.5 }}>
        <strong style={{ color: C.ink }}>{s.items.length} to message, {s.sent.length} sent</strong>{s.opened.length > 0 && `, ${s.opened.length} opened but not confirmed`}. Up to {s.limit} a day, a new list every day.{held && ` Held back: ${held}.`}
      </p>
      <div style={{ display: "grid", gridTemplateColumns: "repeat(3, minmax(0, 1fr))", gap: 8 }}>
        {MODES.map(([k, l]) => (
          <button key={k} className="ht-btn btn-sm" disabled={busy} aria-pressed={s.mode === k} onClick={() => setMode(k)}
            style={{ minHeight: 40, padding: "6px 4px", background: s.mode === k ? C.saffron : C.white, color: s.mode === k ? C.white : C.inkMid, border: `1.5px solid ${s.mode === k ? C.saffron : C.border}` }}>{l}</button>
        ))}
      </div>
      <div aria-live="polite" style={{ fontSize: 12.5, color: C.inkMid, marginTop: 8 }}>
        {s.mode === "phone" ? `Home phone: all ${n("phone")}, in the “Reminders” tab.` : s.mode === "claude" ? `Claude: all ${n("claude")}, after you approve.` : `Home phone: ${n("phone")}. Claude: ${n("claude")}, after you approve.`}
        {s.mode !== s.default_mode && " Changed for today only."} {msg}
      </div>
      <button className="ht-btn btn-ghost btn-sm" style={{ marginTop: 6 }} onClick={() => setShow(!show)}>{show ? "Hide names" : "See all names"}</button>
      {show && (
        <div style={{ marginTop: 6 }}>
          {[...s.opened.map(x => ({ ...x, st: "opened, not confirmed" })), ...s.items, ...s.sent.map(x => ({ ...x, st: "sent ✓" }))].map(x => (
            <div key={x.id} style={{ display: "flex", justifyContent: "space-between", gap: 8, borderTop: `1px solid ${C.border}`, padding: "7px 0", fontSize: 12.5, color: C.ink }}>
              <span>{x.name || "(no name)"} <span style={{ color: C.inkMid }}>{x.tower || ""}{x.dish ? ` · ${x.dish}` : ""}</span></span>
              <span style={{ color: C.inkMid, whiteSpace: "nowrap" }}>{x.sender === "claude" ? "💻" : "📱"} {x.st || `${x.days}d quiet`}</span>
            </div>
          ))}
        </div>
      )}
      {res && res.length > 0 && (
        <div style={{ marginTop: 12 }}>
          <div style={{ fontSize: 13, fontWeight: 800, color: C.ink }}>Results</div>
          <div style={{ fontSize: 11.5, color: C.inkMid, marginBottom: 4 }}>Orders placed within 48 hours of a message. Some would have ordered anyway.</div>
          {res.slice(0, 7).map(r => (
            <div key={r.day} style={{ display: "flex", justifyContent: "space-between", gap: 8, borderTop: `1px solid ${C.border}`, padding: "7px 0", fontSize: 12.5, color: C.ink }}>
              <span>{dayLabel(r.day)} · 📱 {r.phone} · 💻 {r.claude}</span>
              <span>{r.ordered} ordered · ₹{Math.round(r.revenue).toLocaleString("en-IN")}</span>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
