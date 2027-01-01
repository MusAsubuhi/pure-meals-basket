// What a greeting email says and how a batch is sent. Kept apart from index.ts so it can be tested with node.
const SITE = "https://app.puremealsbasket.co.ke";
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

export function compose(g, to) {
  const link = `${SITE}/#/unsubscribe/${to.token}`;
  const who = String(to.name || "").trim().split(/\s+/)[0] || "friend";
  const fill = (s) => s.replaceAll("{name}", who);
  const body = fill(g.body);
  const paras = body.split(/\n{2,}/).map((p) => `<p style="margin:0 0 14px;line-height:1.55">${esc(p).replaceAll("\n", "<br>")}</p>`).join("");
  const html = `<div style="font-family:Arial,sans-serif;max-width:600px;color:#2C1A0E"><div style="background:#2D5A27;color:#fff;padding:20px 24px;border-radius:8px 8px 0 0"><b style="font-size:20px">Pure Meals Basket</b></div><div style="background:#FDF6EC;padding:24px;border-radius:0 0 8px 8px">${paras}<p style="font-size:12px;color:#777;margin:22px 0 0">You receive this because you asked for our greetings. <a href="${link}" style="color:#777">Unsubscribe</a></p></div></div>`;
  return { subject: fill(g.subject), html, text: `${body}\n\nUnsubscribe: ${link}` };
}

/** Sends up to `limit` copies. Each address is claimed first, so two runs can never send anyone two. */
export async function sendBatch(g, people, limit, { claim, post, record, release }) {
  let sent = 0, failed = 0;
  for (const to of people.slice(0, Math.max(0, limit))) {
    if (!(await claim(to.email))) continue;
    let r;
    try { r = await post(to, compose(g, to)); } catch { failed++; break; } // it may have gone, so the claim stays
    if (r.ok) { await record(to.email, "sent"); sent++; continue; }
    failed++;
    if (r.status === 400) { await record(to.email, "failed"); continue; } // this address is no good
    await release(to.email); // the account or the day's limit: try again on a later run
    break;
  }
  return { sent, failed };
}
