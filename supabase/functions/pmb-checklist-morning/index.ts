// Opens the day's checklists and emails each team member what is due. Called by the database, never by a browser.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { deliver } from "./digest.mjs";

const FROM = { name: "Pure Meals Basket", email: "hello@puremealsbasket.co.ke" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } }).schema("pmb");
  const { data: ok } = await db.rpc("check_notify_secret", { p: req.headers.get("x-pmb-secret") || "" });
  if (!ok) return new Response("Forbidden", { status: 403 });

  const today = new Date().toLocaleDateString("en-CA", { timeZone: "Africa/Nairobi" });
  // Asking for the digest also opens the day's lists.
  const got = await db.rpc("ck_digest", { p_day: today });
  if (got.error) { console.error(got.error); return json({ error: "Read failed" }, 500); }
  const key = Deno.env.get("BREVO_API_KEY");
  if (!key) { console.error("BREVO_API_KEY is not set"); return new Response("Email is not set up", { status: 503 }); }

  const out = await deliver(got.data ?? [], today, {
    claim: async (id: string) => {
      const { error } = await db.from("ck_mail").insert({ user_id: id, day: today });
      // Only "already there" means already sent; anything else is a fault to be reported.
      if (error && error.code !== "23505") throw error;
      return !error;
    },
    release: async (id: string) => { await db.from("ck_mail").delete().eq("user_id", id).eq("day", today); },
    send: async (row: { email: string; name: string }, m: { subject: string; html: string; text: string }) => {
      const r = await fetch("https://api.brevo.com/v3/smtp/email", {
        method: "POST",
        headers: { "api-key": key, "Content-Type": "application/json" },
        body: JSON.stringify({ sender: FROM, to: [{ email: row.email, name: row.name }], subject: m.subject, htmlContent: m.html, textContent: m.text, tags: ["pmb-checklists"] }),
      });
      if (!r.ok) console.error("Brevo", r.status, await r.text());
      return r.ok;
    },
  });
  return json(out, out.failed ? 502 : 200);
});
