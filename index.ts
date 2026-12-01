// ACI Place: Fonzip checker (Supabase Edge Function), run every minute by a schedule.
//
// Reads the campaign's PUBLIC donor list and total, the same data anyone sees on the
// Fonzip page, and hands it to the database (_fonzip_sync), which finds donation codes
// (ACI-XXXX) in the messages and adds the credits. No Fonzip account or API key needed.
//
// Donors must tick "Mesajım Gözüksün" (show my message) so the code is readable, and
// ideally "Bağış Miktarım Gözüksün" (show my amount). If the amount is hidden, the database
// works it out from how much the total went up, or sends it to the admin review list.
//
// Secret to set (Supabase > Edge Functions > Secrets):
//   POLL_TOKEN   a long random string; the schedule passes it as ?token=...
// Optional (defaults are your campaign):
//   FONZIP_ORG (birdilektut), FONZIP_CAMPAIGN_ID (31825),
//   FONZIP_CAMPAIGN_SLUG (i-zmir-amerikan-koleji---hayalimi-paylas)
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
//
// Deploy with JWT verification off (the schedule uses the token instead):
//   supabase functions deploy fonzip-poll --no-verify-jwt

import { createClient } from "npm:@supabase/supabase-js@2.119.0";

const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const ORG = env("FONZIP_ORG", "birdilektut");
const ID = env("FONZIP_CAMPAIGN_ID", "31825");
const SLUG = env("FONZIP_CAMPAIGN_SLUG", "i-zmir-amerikan-koleji---hayalimi-paylas");
const BASE = `https://fonzip.com/${ORG}/kampanya`;
const HEADERS = { "User-Agent": "ACI-Place-donation-checker (makeawishaci@gmail.com)", "Accept": "application/json, text/html" };
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });

// "1.500 TL", "₺1.250,50", "50" -> number (Turkish format: . thousands, , decimals)
export function tl(v: unknown): number | null {
  if (typeof v === "number") return v;
  if (v == null) return null;
  let s = String(v).replace(/[^\d.,]/g, "");
  if (!s) return null;
  if (s.includes(",")) s = s.replace(/\./g, "").replace(",", ".");
  else if (/^\d{1,3}(\.\d{3})+$/.test(s)) s = s.replace(/\./g, "");
  const n = Number(s);
  return Number.isFinite(n) ? n : null;
}

async function getJson(url: string) {
  const r = await fetch(url, { headers: { ...HEADERS, "X-Requested-With": "XMLHttpRequest" } });
  if (!r.ok) throw new Error(`${url} -> ${r.status}`);
  return r.json();
}

// the "1.500 TL Toplam Bağış" figure on the campaign page
async function getTotal(): Promise<number> {
  const r = await fetch(`${BASE}/${SLUG}`, { headers: HEADERS });
  if (!r.ok) throw new Error(`campaign page -> ${r.status}`);
  const html = (await r.text()).replace(/<[^>]+>/g, " ").replace(/&nbsp;/g, " ").replace(/\s+/g, " ");
  const i = html.indexOf("Toplam Bağış");
  if (i < 0) throw new Error("total not found on campaign page");
  const m = html.slice(Math.max(0, i - 200), i).match(/([\d.,]+)\s*(TL|₺)\s*$/);
  const n = m ? tl(m[1]) : null;
  if (n == null) throw new Error("could not read total");
  return n;
}

Deno.serve(async (req) => {
  const token = env("POLL_TOKEN");
  if (!token || new URL(req.url).searchParams.get("token") !== token) return new Response("forbidden", { status: 403 });
  try {
    const { data: st } = await db.from("fonzip_state").select("last_count").eq("id", 1).maybeSingle();
    const count = Number((await getJson(`${BASE}/${ID}/bagisci-sayisi`)).count);
    const total = await getTotal();
    const need = st ? Math.max(0, count - st.last_count) : 0;

    // newest first; follow "next" pages until we have the new ones (at most 20 pages)
    const entries: { message: string | null; amount: number | null }[] = [];
    let url = `${BASE}/${ID}/bagiscilar?o=t`;
    for (let page = 0; page < 20 && entries.length < need; page++) {
      const j = await getJson(url);
      for (const d of j.donation_list ?? []) entries.push({ message: d.message ?? null, amount: d.amount_visible ? tl(d.amount) : null });
      if (!j.next) break;
      url = `${BASE}/${ID}/bagiscilar?o=t&after=${encodeURIComponent(j.next)}`;
    }

    const { data, error } = await db.rpc("_fonzip_sync", { p_count: count, p_total: total, p_entries: entries.slice(0, Math.max(need, 1)) });
    if (error) throw error;
    return Response.json({ count, total, result: data });
  } catch (e) {
    console.error("fonzip-poll", e);
    await db.from("fonzip_state").update({ last_run: new Date().toISOString(), last_note: "error: " + String(e).slice(0, 200) }).eq("id", 1);
    return new Response("error: " + String(e), { status: 500 });
  }
});
