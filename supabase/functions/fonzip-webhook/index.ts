// ACI Place: Fonzip web trigger receiver (Supabase Edge Function)
//
// Fonzip calls this URL each time a donation changes. The call only carries
// { id, webhook_id, operation, status }, so we look the donation up with
// Fonzip's API and pass amount + message to the database, which finds the
// donation code (ACI-XXXX) and adds the credits. Nothing here trusts the
// browser: credits only come from data fetched from Fonzip itself.
//
// Secrets to set (Supabase > Edge Functions > Secrets):
//   WEBHOOK_TOKEN       a long random string; also goes at the end of the URL you give Make-A-Wish
//   FONZIP_DETAIL_URL   the "Get Donation Detail" address from Fonzip's API docs, with {id} where the id goes
//   FONZIP_API_KEY      the API key Make-A-Wish gives you
//   FONZIP_AUTH_HEADER  (optional) header name for the key, default "Authorization" with "Bearer <key>"
//   FONZIP_CAMPAIGN     (optional) only accept donations whose campaign contains this text,
//                       e.g. i-zmir-amerikan-koleji---hayalimi-paylas
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
//
// Deploy with JWT verification OFF (Fonzip cannot send a Supabase login token):
//   supabase functions deploy fonzip-webhook --no-verify-jwt

import { createClient } from "npm:@supabase/supabase-js@2.119.0";

const env = (k: string) => Deno.env.get(k) ?? "";
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });

// Fonzip: operation 1 = donation; status 3 = successful, 4 = returned (refund)
const DONATION = 1, SUCCESS = 3, RETURNED = 4;

// Pull a value out of the donation detail whatever Fonzip calls it.
function pick(obj: any, keys: string[]): any {
  for (const k of keys) {
    const v = k.split(".").reduce((o, part) => (o == null ? undefined : o[part]), obj);
    if (v !== undefined && v !== null && v !== "") return v;
  }
  return undefined;
}

async function fetchDetail(id: string) {
  const url = env("FONZIP_DETAIL_URL").replace("{id}", encodeURIComponent(id));
  const header = env("FONZIP_AUTH_HEADER") || "Authorization";
  const value = header === "Authorization" ? `Bearer ${env("FONZIP_API_KEY")}` : env("FONZIP_API_KEY");
  const res = await fetch(url, { headers: { [header]: value, Accept: "application/json" } });
  if (!res.ok) throw new Error(`Fonzip detail ${res.status}: ${(await res.text()).slice(0, 200)}`);
  const body = await res.json();
  return body?.data ?? body;
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const token = env("WEBHOOK_TOKEN");
  if (!token || url.searchParams.get("token") !== token) return new Response("forbidden", { status: 403 });
  if (req.method !== "POST") return new Response("ok");   // lets Fonzip's "test" button succeed

  let ev: any;
  try { ev = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  const id = String(ev?.id ?? "");
  if (!id || Number(ev?.operation) !== DONATION) return Response.json({ ignored: true });
  const status = Number(ev?.status);
  if (status !== SUCCESS && status !== RETURNED) return Response.json({ ignored: true, status });

  try {
    const d = await fetchDetail(id);
    const campaign = String(pick(d, ["campaign.slug", "campaign_slug", "campaign.url", "campaign_url", "campaign.name", "campaign_id"]) ?? "");
    const want = env("FONZIP_CAMPAIGN");
    if (want && !campaign.includes(want)) return Response.json({ ignored: true, reason: "other campaign" });

    const amount = Number(String(pick(d, ["amount", "total", "price", "tutar", "donation_amount"]) ?? "0").replace(",", "."));
    const message = String(pick(d, ["message", "note", "mesaj", "comment", "description"]) ?? "");
    const email = pick(d, ["email", "donor.email", "donor_email", "user.email"]) ?? null;

    const { data, error } = await db.rpc("_credit_donation", {
      p_id: `F-${id}`, p_amount: amount, p_message: message, p_email: email,
      p_status: status === RETURNED ? "refunded" : "ok", p_source: "fonzip",
    });
    if (error) throw error;
    return Response.json({ result: data });
  } catch (e) {
    console.error("fonzip-webhook", id, e);
    // 500 makes Fonzip retry (it tries 3 times)
    return new Response("error", { status: 500 });
  }
});
