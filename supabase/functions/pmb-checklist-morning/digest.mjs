// The words of the morning checklist email. Kept apart from index.ts so it can be tested with node.
const LINK = "https://team.puremealsbasket.co.ke/#/staff/lists";
const CYCLE = { daily: "Daily", weekly: "Weekly", monthly: "Monthly", quarterly: "Quarterly", half_yearly: "Half-yearly", yearly: "Yearly" };
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const day = (d) => new Date(d + "T00:00:00Z").toLocaleDateString("en-GB", { weekday: "long", day: "numeric", month: "long", timeZone: "UTC" }).replace(",", "");

export function compose(row, today) {
  if (!row.due.length && !row.to_sign && !row.review && !row.missed.length) return null;
  const first = String(row.name || "").trim().split(/\s+/)[0] || "there";
  // A long backlog is counted, not listed.
  const some = (items, n) => (items.length > n ? [...items.slice(0, n), `and ${items.length - n} more`] : items);
  const due = some(row.due.map((l) => l.state === "sent_back" ? `${CYCLE[l.cycle]}: sent back, needs a correction${l.note ? `: ${l.note}` : ""}` : `${CYCLE[l.cycle]}: ${l.left ? `${l.left} to mark` : "ready to send"}, ${l.due_on === today ? "due today" : l.due_on < today ? `was due ${day(l.due_on)}` : `due ${day(l.due_on)}`}`), 6);
  const sign = row.to_sign ? `${row.to_sign} ${row.to_sign === 1 ? "list is" : "lists are"} waiting for your signature` : "";
  const review = row.review ? `${row.review} of your own lists ${row.review === 1 ? "is" : "are"} waiting for your Friday review` : "";
  const missed = some(row.missed.map((m) => `${m.name}: ${CYCLE[m.cycle].toLowerCase()} list not sent, was due ${day(m.due_on)}`), 8);
  const list = (title, items) => (items.length ? `<p style="margin:14px 0 4px"><b>${title}</b></p><ul style="margin:0;padding-left:20px">${items.map((i) => `<li>${esc(i)}</li>`).join("")}</ul>` : "");
  const html = `<div style="font-family:Arial,sans-serif;max-width:600px;color:#2C2C2C"><div style="background:#2D5A27;color:#fff;padding:20px 24px;border-radius:8px 8px 0 0"><b style="font-size:20px">Pure Meals Basket</b></div><div style="background:#FAF8F5;padding:24px;border:1px solid #e6e0d4;border-top:0;border-radius:0 0 8px 8px"><p style="margin:0">Hello ${esc(first)},</p>${list("Your checklists", due)}${sign ? `<p style="margin:14px 0 0">${sign}.</p>` : ""}${review ? `<p style="margin:14px 0 0">${review}.</p>` : ""}${list("Not sent", missed)}<p style="margin:20px 0 0"><a href="${LINK}" style="background:#D4860A;color:#fff;padding:12px 22px;border-radius:6px;text-decoration:none;font-weight:600">Open your checklists</a></p></div></div>`;
  const text = [`Hello ${first},`, ...due, sign, review, ...missed, `Open: ${LINK}`].filter(Boolean).join("\n");
  return { subject: `Your checklists for ${day(today)}`, html, text };
}

// One person's failure must not stop the others, and must leave them free to be tried again.
export async function deliver(rows, today, { claim, send, release }) {
  let sent = 0, failed = 0;
  for (const row of rows) {
    const m = compose(row, today);
    if (!m) continue;
    let mine = false;
    try { mine = await claim(row.user_id); } catch (e) { console.error(e); failed++; continue; }
    if (!mine) continue;
    let ok = false;
    try { ok = await send(row, m); } catch { ok = false; }
    if (ok) sent++; else { failed++; await release(row.user_id); }
  }
  return { sent, failed };
}
