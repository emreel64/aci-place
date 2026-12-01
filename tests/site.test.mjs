// End-to-end test: the real site in Chrome, with Supabase's REST/RPC calls answered by the real schema in PGlite.
import { PGlite } from '@electric-sql/pglite';
import { chromium } from 'playwright-core';
import fs from 'node:fs';

const SCHEMA = '/home/claude/aci-place-live/supabase/schema.sql';
const SITE = '/home/claude/aci-place-live/web/index.html';
const URL0 = 'https://testref.supabase.co';

const db = new PGlite();
await db.exec(`create role anon; create role authenticated; create role service_role; create role supabase_auth_admin;
create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid(), email text, raw_user_meta_data jsonb default '{}');
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;`);
await db.exec(fs.readFileSync(SCHEMA, 'utf8'));
const argTypes = {};
for (const r of (await db.query(`select p.proname, p.proargnames, array(select format_type(t, null) from unnest(p.proargtypes) t) as types
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'`)).rows) argTypes[r.proname] = r;

async function signup(email, hd) {
  return (await db.query(`insert into auth.users (email, raw_user_meta_data) values ($1, $2) returning id`,
    [email, { email_verified: true, ...(hd ? { custom_claims: { hd } } : {}) }])).rows[0].id;
}
const users = {
  admin: { email: 'eel@my.aci.k12.tr', id: await signup('eel@my.aci.k12.tr', 'my.aci.k12.tr') },
  stu: { email: 'deniz@my.aci.k12.tr', id: await signup('deniz@my.aci.k12.tr', 'my.aci.k12.tr') },
  gmail: { email: 'someone@gmail.com', id: await signup('someone@gmail.com', null) },
};

function fakeJwt(u) {
  const b = o => Buffer.from(JSON.stringify(o)).toString('base64url');
  return `${b({ alg: 'HS256', typ: 'JWT' })}.${b({ sub: u.id, email: u.email, role: 'authenticated', aud: 'authenticated', exp: Math.floor(Date.now() / 1000) + 3600 })}.sig`;
}
const tokenToUid = {};

async function rpc(fn, args, uid) {
  const meta = argTypes[fn]; if (!meta) return [404, { message: 'no function ' + fn }];
  const names = meta.proargnames || [];
  const parts = [], vals = [];
  names.forEach((n, k) => { if (n in args) { vals.push(args[n] === null ? null : String(args[n])); parts.push(`${n} => $${vals.length}::${meta.types[k]}`); } });
  try {
    await db.exec(`select set_config('test.uid', '${uid || ''}', false)`);
    const r = await db.query(`select to_jsonb(public.${fn}(${parts.join(', ')})) as v`, vals);
    return [200, r.rows[0].v];
  } catch (e) { return [400, { message: e.message, code: 'P0001' }]; }
}

const browser = await chromium.launch({ executablePath: '/usr/bin/google-chrome' });
let fails = 0; const ok = (c, l) => { console.log((c ? 'PASS ' : 'FAIL ') + l); if (!c) fails++; };

async function openAs(who, viewport = { width: 1280, height: 860 }) {
  const ctx = await browser.newContext({ viewport });
  await ctx.grantPermissions(['clipboard-read', 'clipboard-write']);
  const page = await ctx.newPage();
  const errs = []; page.on('pageerror', e => errs.push(e.message));
  await page.route('https://cdn.jsdelivr.net/**', r => r.fulfill({ path: '/home/claude/pgtest/node_modules/@supabase/supabase-js/dist/umd/supabase.js', contentType: 'application/javascript' }));
  await page.route(URL0 + '/**', async route => {
    const req = route.request(), u = new URL(req.url());
    const cors = { 'access-control-allow-origin': '*', 'access-control-allow-headers': '*', 'access-control-allow-methods': '*' };
    if (req.method() === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
    const tok = (req.headers()['authorization'] || '').replace('Bearer ', '');
    const uid = tokenToUid[tok] || null;
    if (u.pathname.startsWith('/rest/v1/rpc/')) {
      const [st, body] = await rpc(u.pathname.split('/').pop(), req.postData() ? JSON.parse(req.postData()) : {}, uid);
      return route.fulfill({ status: st, headers: { ...cors, 'content-type': 'application/json' }, body: JSON.stringify(body) });
    }
    if (u.pathname === '/auth/v1/user') {
      const usr = Object.values(users).find(x => x.id === uid);
      return route.fulfill({ status: usr ? 200 : 401, headers: { ...cors, 'content-type': 'application/json' }, body: JSON.stringify(usr ? { id: usr.id, email: usr.email, aud: 'authenticated', role: 'authenticated' } : { message: 'no' }) });
    }
    if (u.pathname.startsWith('/auth/v1/logout')) return route.fulfill({ status: 204, headers: cors });
    return route.fulfill({ status: 404, headers: cors, body: '{}' });
  });
  const html = fs.readFileSync(SITE, 'utf8').replace("https://YOUR-PROJECT.supabase.co", URL0).replace('YOUR-PUBLISHABLE-OR-ANON-KEY', 'anon-test-key');
  fs.writeFileSync('/tmp/live_test.html', html);
  if (who) {
    const tok = fakeJwt(who); tokenToUid[tok] = who.id;
    const session = { access_token: tok, refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 3600,
      user: { id: who.id, email: who.email, aud: 'authenticated', role: 'authenticated', app_metadata: {}, user_metadata: {} } };
    await page.addInitScript(([k, v]) => localStorage.setItem(k, v), ['sb-testref-auth-token', JSON.stringify(session)]);
  }
  await page.goto('file:///tmp/live_test.html'); await page.waitForTimeout(1200);
  return { page, errs, ctx };
}
const pt = async (page, x, y) => { const b = await page.locator('#cv').boundingBox(); return [b.x + b.width * (x + .5) / 200, b.y + b.height * (y + .5) / 200]; };

// 1. guest
let { page, errs } = await openAs(null);
ok(await page.locator('#signin').isVisible() && !(await page.locator('#setup').count()), 'guest view loads, configured');
await page.locator('#gbtn').count();
await page.click('#placebtn'); ok(await page.locator('#login').isVisible(), 'guest Place pixel asks to sign in');
ok(errs.length === 0, 'no page errors (guest) ' + errs.join(' | '));
await page.close();

// 2. refused gmail account gets signed out with a message
({ page, errs } = await openAs(users.gmail));
ok(await page.locator('#login').isVisible() && /can't paint here/.test(await page.innerText('#lwhy')), 'gmail account refused: ' + (await page.innerText('#lwhy')).slice(0, 80));
await page.close();

// 3. student: rules, paint, credits, report
({ page, errs } = await openAs(users.stu));
ok(await page.locator('#rules').isVisible(), 'student sees rules first');
await page.check('#rcheck'); await page.click('#raccept'); await page.waitForTimeout(300);
ok(!(await page.locator('#rules').isVisible()), 'rules accepted');
ok((await page.innerText('#credbtn')).includes('3 credits'), 'student has 3 credits: ' + await page.innerText('#credbtn'));
await page.click('#zlock');
for (let k = 0; k < 3; k++) {
  await page.mouse.click(...await pt(page, 50 + k, 60)); await page.waitForTimeout(80);
  await page.click('#placebtn'); await page.locator('#pal button').nth(5).click(); await page.click('#pok'); await page.waitForTimeout(450);
}
ok((await page.innerText('#credbtn')).includes('Get credits (0)'), 'after 3 pixels: ' + await page.innerText('#credbtn'));
let canvas = (await rpc('get_canvas', {}, null))[1]; let bytes = Buffer.from(canvas.data, 'base64');
ok(bytes[60 * 200 + 50] === 6 && bytes[60 * 200 + 52] === 6, 'pixels saved in the database');
await page.mouse.click(...await pt(page, 50, 60)); await page.waitForTimeout(900);
ok((await page.innerText('#pinfo')) === 'You', 'pixel info from server: ' + await page.innerText('#pinfo'));
await page.click('#placebtn'); ok(await page.locator('#plans').isVisible(), 'out of credits opens plans');
const code = await page.innerText('#pcode'); ok(/^ACI-[A-Z2-9]{4}$/.test(code), 'code shown: ' + code);
await page.click('#pclose');
await page.click('#rep'); const a = await pt(page, 48, 58), c2 = await pt(page, 54, 62);
await page.mouse.move(...a); await page.mouse.down(); await page.mouse.move(...c2, { steps: 5 }); await page.mouse.up();
await page.click('#send'); await page.waitForTimeout(300);
ok(/Reported \(1 of 3\)/.test(await page.innerText('#toast')), 'report sent: ' + await page.innerText('#toast'));
ok(errs.length === 0, 'no page errors (student) ' + errs.join(' | '));

// 4. admin: credits by simulated donation reach the student live
let adm = await openAs(users.admin);
await adm.page.check('#rcheck'); await adm.page.click('#raccept'); await adm.page.waitForTimeout(400);
ok(await adm.page.locator('#drawer').isVisible(), 'admin lands on admin page');
ok((await adm.page.innerText('#flags')).includes('1 report'), 'admin sees the report');
await adm.page.fill('#wemail', 'iyi şanslar ' + code); await adm.page.fill('#wamt', '50'); await adm.page.click('#wh'); await adm.page.waitForTimeout(400);
ok((await adm.page.innerText('#wmsg')) === 'Credited.', 'simulated 50 TL donation credited');
await page.evaluate(() => window.dispatchEvent(new Event('focus'))); await page.waitForTimeout(500);
ok((await page.innerText('#credbtn')).includes('120 credits'), 'student sees 120 credits: ' + await page.innerText('#credbtn'));
ok(/\+120 credits arrived/.test(await page.innerText('#toast')), 'student gets "credits arrived" toast');
await adm.page.fill('#bemail', 'deniz@my.aci.k12.tr'); await adm.page.click('#rev'); await adm.page.waitForTimeout(400);
ok(/Reverted 3 pixels/.test(await adm.page.innerText('#toast')), 'admin reverts student: ' + await adm.page.innerText('#toast'));
canvas = (await rpc('get_canvas', {}, null))[1]; bytes = Buffer.from(canvas.data, 'base64');
ok(bytes[60 * 200 + 50] === 0, 'reverted in the database');
ok((await adm.page.innerText('#users')).includes('deniz@my.aci.k12.tr'), 'users table filled');
ok((await adm.page.innerText('#refused')).includes('someone@gmail.com'), 'refused sign-ins listed');
await adm.page.screenshot({ path: '/tmp/live_admin.png' });
ok(adm.errs.length === 0, 'no page errors (admin) ' + adm.errs.join(' | '));

// 5. phone size
const m = await openAs(users.stu, { width: 390, height: 780 });
await m.page.screenshot({ path: '/tmp/live_phone.png' });
ok(m.errs.length === 0, 'no page errors (phone)');

console.log(fails ? `\n${fails} FAILED` : '\nALL PASSED');
await browser.close(); process.exit(fails ? 1 : 0);
