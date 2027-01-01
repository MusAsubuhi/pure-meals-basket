// Drafts the coming greetings, sends today's approved one, and tells the owners about one still waiting. Called by the database.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { sendBatch } from "./due.mjs";

const FROM = { name: "Pure Meals Basket", email: "hello@puremealsbasket.co.ke" };
const PER_RUN = 40; // the free email plan allows 300 a day, shared with everything else
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const svc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const db = svc.schema("pmb");
  const { data: ok } = await db.rpc("check_notify_secret", { p: req.headers.get("x-pmb-secret") || "" });
  if (!ok) return new Response("Forbidden", { status: 403 });
  const key = Deno.env.get("BREVO_API_KEY");
  if (!key) { console.error("BREVO_API_KEY is not set"); return new Response("Email is not set up", { status: 503 }); }
  const post = (to: { email: string; name?: string }, m: { subject: string; html: string; text: string }) =>
    fetch("https://api.brevo.com/v3/smtp/email", {
      method: "POST", headers: { "api-key": key, "Content-Type": "application/json" },
      body: JSON.stringify({ sender: FROM, to: [{ email: to.email, name: to.name || undefined }], subject: m.subject, htmlContent: m.html, textContent: m.text, tags: ["pmb-greetings"] }),
    });

  const today = new Date().toLocaleDateString("en-CA", { timeZone: "Africa/Nairobi" });
  const drafted = await db.rpc("greet_draft", { p_today: today });
  if (drafted.error) return json({ error: drafted.error.message }, 500);
  const waitingOwner = await db.from("greetings").select("id,name").eq("send_on", today).eq("status", "draft").is("approved_at", null);
  if (waitingOwner.error) return json({ error: waitingOwner.error.message }, 500);

  let sent = 0, failed = 0, told = 0;
  for (const g of waitingOwner.data ?? []) {
    const claim = await db.from("greetings").update({ told_on: today }).eq("id", g.id).or(`told_on.is.null,told_on.neq.${today}`).select("id");
    if (claim.error || !claim.data?.length) continue;
    const owners = await db.from("staff").select("user_id,full_name").eq("role", "owner").eq("active", true);
    for (const o of owners.data ?? []) {
      const u = await svc.auth.admin.getUserById(o.user_id);
      const email = u.data.user?.email;
      const text = `The ${g.name} greeting is not approved, so it has not gone out. Approve it before 5.30 pm today and it still will.\n\nhttps://team.puremealsbasket.co.ke/#/staff/greetings`;
      if (email && (await post({ email, name: o.full_name }, { subject: `Not sent: ${g.name} greeting`, text, html: `<p>${text.replace(/\n+/g, "<br>")}</p>` })).ok) told++;
    }
  }

  const due = await db.rpc("greet_due", { p_today: today });
  if (due.error) return json({ error: due.error.message }, 500);
  for (const g of due.data ?? []) {
    if (!g.approved_at) continue;
    const quota = await db.rpc("greet_quota", { p_today: today });
    if (quota.error) return json({ error: quota.error.message }, 500);
    const room = Math.min(PER_RUN - sent - failed, quota.data);
    if (room <= 0) break;
    // start only if still approved: wording changed a moment ago must not go out
    const go = await db.rpc("greet_claim", { p_id: g.id, p_subject: g.subject, p_body: g.body });
    if (go.error) return json({ error: go.error.message }, 500);
    if (!go.data) continue;
    const people = await db.rpc("greet_waiting", { p_id: g.id, p_limit: room });
    if (people.error) return json({ error: people.error.message }, 500);
    const r = await sendBatch(g, people.data ?? [], room, {
      claim: async (email: string) => !(await db.from("greet_sends").insert({ greeting_id: g.id, email })).error,
      post,
      record: async (email: string, status: string) => { await db.from("greet_sends").update({ status }).eq("greeting_id", g.id).eq("email", email); },
      release: async (email: string) => { await db.from("greet_sends").delete().eq("greeting_id", g.id).eq("email", email); },
    });
    sent += r.sent; failed += r.failed;
    await db.rpc("greet_finish", { p_id: g.id });
    if (r.stop) break;
  }
  return json({ ok: true, drafted: drafted.data, sent, failed, told });
});
