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

/** Only an answer that blames the recipient marks an address as bad. "Sender is not valid" is our own setup. */
async function badAddress(r) {
  if (r.status !== 400 && r.status !== 422) return false;
  let m = "";
  try { m = String((await r.json()).message || ""); } catch { return false; }
  return !/sender|account|activat/i.test(m) && /\bto\b|recipient|email/i.test(m);
}

/**
 * Sends up to `limit` copies. Each address is claimed first, and stays claimed unless Brevo clearly refused,
 * so two runs can never send anyone two. `stop` means: send nothing more in this run.
 */
export async function sendBatch(g, people, limit, { claim, post, record, release }) {
  let sent = 0, failed = 0, unheard = 0;
  for (const to of people.slice(0, Math.max(0, limit))) {
    if (!(await claim(to.email))) continue;
    let r = null;
    try { r = await post(to, compose(g, to)); } catch { /* it may have gone */ }
    if (r?.ok) { await record(to.email, "sent"); sent++; unheard = 0; continue; }
    failed++;
    if (!r || r.status >= 500) {
      await record(to.email, "unsure");
      if (++unheard >= 3) return { sent, failed, stop: true };
      continue;
    }
    if (await badAddress(r)) { await record(to.email, "failed"); continue; }
    await release(to.email); // our account, sender or the day's limit: nothing left, try again on a later run
    return { sent, failed, stop: true };
  }
  return { sent, failed, stop: false };
}
