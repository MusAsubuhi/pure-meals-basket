import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// The only public route into the two PMB forms once the bot check is on: Turnstile is verified here, on the server,
// then the form is saved with the service role. Nothing is emailed to the address typed into a form.
const ORIGINS = ["https://www.puremealsbasket.co.ke", "https://puremealsbasket.co.ke", "https://app.puremealsbasket.co.ke"];

function cors(req: Request) {
  const o = req.headers.get("origin") || "";
  return {
    "Access-Control-Allow-Origin": ORIGINS.includes(o) ? o : ORIGINS[0],
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}
const json = (req: Request, body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors(req), "Content-Type": "application/json" } });
const text = (v: unknown, max: number) => String(v ?? "").trim().slice(0, max);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors(req) });
  if (req.method !== "POST") return json(req, { error: "Method not allowed" }, 405);

  const secret = Deno.env.get("TURNSTILE_SECRET_KEY");
  if (!secret) return json(req, { error: "The security check is not set up yet. Please WhatsApp us on 0737 953 292." }, 503);

  let body: any;
  try { body = await req.json(); } catch { return json(req, { error: "Invalid request" }, 400); }
  if (text(body?.website, 200)) return json(req, { error: "Could not submit your form" }, 400);
  const token = String(body?.token ?? "");
  if (!token || token.length > 2048) return json(req, { error: "Please complete the security check and try again." }, 403);

  const form = new FormData();
  form.append("secret", secret);
  form.append("response", token);
  const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim();
  if (ip) form.append("remoteip", ip);
  let check: { success?: boolean } = {};
  try {
    check = await (await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", { method: "POST", body: form })).json();
  } catch {
    return json(req, { error: "The security check could not be reached. Please try again." }, 502);
  }
  if (!check.success) return json(req, { error: "The security check failed. Please try again." }, 403);

  const svc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const p = body.payload ?? {};
  const fail = (e: { code?: string; message: string }) => {
    // P0001 carries our own plain-language messages; anything else stays in the logs.
    if (e.code === "P0001") return json(req, { error: e.message }, 400);
    console.error(e);
    return json(req, { error: "Could not save your form. Please try again or WhatsApp us." }, 400);
  };

  if (body.kind === "feedback") {
    const row = { name: text(p.name, 120), phone: text(p.phone, 20), event_type: text(p.event_type, 60), experience: text(p.experience, 2000), star_rating: Number(p.star_rating) };
    if (row.name.length < 2 || row.phone.replace(/\D/g, "").length < 9 || !row.event_type || !row.experience || !(Number.isInteger(row.star_rating) && row.star_rating >= 1 && row.star_rating <= 5)) {
      return json(req, { error: "Please fill in every field and choose a star rating." }, 400);
    }
    const { error } = await svc.from("feedback").insert(row);
    return error ? fail(error) : json(req, { ok: true });
  }

  if (body.kind === "request") {
    const { data, error } = await svc.schema("pmb").rpc("submit_request", { p_customer: p.p_customer, p_items: p.p_items, p_details: p.p_details, p_honeypot: "" });
    return error ? fail(error) : json(req, { ok: true, result: data });
  }
  return json(req, { error: "Unknown form" }, 400);
});
