import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// Internal alerts to approvers (active owners) only. Called by the database, never by a browser.
// It cannot email a customer: the recipient list is built from the owner logins and nothing else.
const FROM = { name: "PMB enquiry desk", email: "hello@puremealsbasket.co.ke" };
const DESK = "https://team.puremealsbasket.co.ke/#/staff/desk";
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
const when = (d: string) => new Date(d).toLocaleString("en-KE", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", timeZone: "Africa/Nairobi" });

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const svc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const db = svc.schema("pmb");

  const { data: ok } = await db.rpc("check_notify_secret", { p: req.headers.get("x-pmb-secret") || "" });
  if (!ok) return new Response("Forbidden", { status: 403 });
  const key = Deno.env.get("BREVO_API_KEY");
  if (!key) { console.error("BREVO_API_KEY is not set"); return new Response("Email is not set up", { status: 503 }); }

  const body = await req.json().catch(() => ({}));
  let subject = "", html = "";

  if (body.type === "new") {
    const { data: ev } = await db.from("enquiry_events").select("detail,channel,at,enquiry_id").eq("id", body.event_id).maybeSingle();
    if (!ev) return new Response("Nothing to send");
    const { data: e } = await db.from("enquiries").select("name,phone,email").eq("id", ev.enquiry_id).single();
    subject = `New ${ev.channel} enquiry: ${e!.name}`.slice(0, 120);
    html = `<p><strong>${esc(e!.name)}</strong> ${esc(e!.phone)} ${esc(e!.email)}</p><p>${esc(ev.detail)}</p><p>Received ${esc(when(ev.at))}</p><p><a href="${DESK}">Open the follow-up desk</a></p>`;
  } else if (body.type === "summary") {
    const today = new Date().toLocaleDateString("en-CA", { timeZone: "Africa/Nairobi" });
    const { data: rows, error } = await db.from("enquiries").select("name,phone,status,waiting_since,next_follow_up")
      .or(`status.eq.WAITING_US,and(status.neq.DONE,next_follow_up.lte.${today})`).order("waiting_since", { ascending: true, nullsFirst: false });
    if (error) { console.error(error); return new Response("Read failed", { status: 500 }); }
    const late = (r: any) => r.status === "WAITING_US" && Date.now() - new Date(r.waiting_since).getTime() > 86400000;
    subject = rows!.length ? `PMB: ${rows!.length} to follow up, ${rows!.filter(late).length} waiting over 24 hours` : "PMB: nobody is waiting";
    html = (rows!.length
      ? "<ul>" + rows!.map((r: any) => `<li><strong>${esc(r.name)}</strong> ${esc(r.phone)}: ${r.status === "WAITING_US" ? "waiting for us since " + esc(when(r.waiting_since)) + (late(r) ? " (over 24 hours)" : "") : "follow up due " + esc(r.next_follow_up)}</li>`).join("") + "</ul>"
      : "<p>Nobody is waiting for a reply and no follow-up is due.</p>") + `<p><a href="${DESK}">Open the follow-up desk</a></p>`;
  } else return new Response("Unknown type", { status: 400 });

  const { data: owners } = await db.from("staff").select("user_id").eq("role", "owner").eq("active", true);
  const to: { email: string }[] = [];
  for (const o of owners ?? []) {
    const { data } = await svc.auth.admin.getUserById(o.user_id);
    if (data.user?.email) to.push({ email: data.user.email });
  }
  if (!to.length) return new Response("No approvers");

  let sent = 0;
  for (const r of to) {
    const res = await fetch("https://api.brevo.com/v3/smtp/email", {
      method: "POST",
      headers: { "api-key": key, "Content-Type": "application/json" },
      body: JSON.stringify({ sender: FROM, to: [r], subject, htmlContent: html, tags: ["pmb-desk"] }),
    });
    if (res.ok) sent++; else console.error("Brevo", res.status, await res.text());
  }
  return new Response(JSON.stringify({ sent, of: to.length }), { status: sent === to.length ? 200 : 502 });
});
