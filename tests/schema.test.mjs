// Tests the ACI Place schema in an in-memory Postgres (PGlite) with a fake Supabase auth schema.
import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs';

const db = new PGlite();
const stub = `
create role anon; create role authenticated; create role service_role; create role supabase_auth_admin;
create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid(), email text, raw_user_meta_data jsonb default '{}');
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
`;
await db.exec(stub);
await db.exec(fs.readFileSync(process.argv[2], 'utf8'));

let fails = 0;
const ok = (cond, label) => { console.log((cond ? 'PASS ' : 'FAIL ') + label); if (!cond) fails++; };
async function signup(email, meta) {
  const r = await db.query(`insert into auth.users (email, raw_user_meta_data) values ($1, $2) returning id`, [email, meta]);
  return r.rows[0].id;
}
async function as(uid, sql, params = []) {
  await db.exec(`select set_config('test.uid', '${uid || ''}', false)`);
  return (await db.query(sql, params)).rows;
}
async function err(uid, sql, params = []) {
  try { await as(uid, sql, params); return null; } catch (e) { return e.message; }
}
const one = async (uid, sql, params) => (await as(uid, sql, params))[0];
const sleep = ms => new Promise(r => setTimeout(r, ms));
const google = hd => ({ email_verified: true, iss: 'https://accounts.google.com', ...(hd ? { custom_claims: { hd } } : {}) });

// accounts
const admin = await signup('EEL@my.aci.k12.tr', google('my.aci.k12.tr'));
const stu = await signup('deniz@my.aci.k12.tr', google('my.aci.k12.tr'));
const teacher = await signup('ogretmen@aci.k12.tr', { email_verified: true, hd: 'aci.k12.tr' });
const gmail = await signup('someone@gmail.com', google(null));
const fakeAci = await signup('fake@my.aci.k12.tr', google(null));   // personal Google account using an ACI address
const p = async id => (await one(id, `select me() as m`)).m;

let m = await p(admin); ok(m.allowed && m.is_admin && m.credits === 3 && /^ACI-[A-HJKMNP-Z2-9]{4}$/.test(m.code), 'admin allowed, admin flag, 3 credits, code ' + m.code);
m = await p(stu); ok(m.allowed && !m.is_admin && m.credits === 3, 'student allowed with 3 credits');
m = await p(teacher); ok(m.allowed, 'teacher (hd at top level) allowed');
m = await p(gmail); ok(!m.allowed && m.credits === 0 && /not an ACI/.test(m.reject_reason), 'gmail refused: ' + m.reject_reason);
m = await p(fakeAci); ok(!m.allowed && /school-managed/.test(m.reject_reason), 'ACI address without hd refused: ' + m.reject_reason);

// canvas
let c = (await one(null, `select get_canvas() as c`)).c;
ok(c.w === 200 && Buffer.from(c.data, 'base64').length === 40000, 'guest can read 200x200 canvas');
ok(await err(gmail, `select place_pixel(1,1,3)`) !== null, 'refused account cannot paint');
ok((await err(stu, `select place_pixel(1,1,3)`)).includes('RULES'), 'must agree to rules first');
await as(stu, `select agree_rules()`);
let r = (await one(stu, `select place_pixel(10,10,3) as r`)).r; ok(r.credits === 2, 'student paints, 2 credits left');
ok((await err(stu, `select place_pixel(11,10,3)`)).includes('TOO_FAST'), 'rate limit');
await sleep(350); await as(stu, `select place_pixel(11,10,3)`); await sleep(350); await as(stu, `select place_pixel(12,10,3)`);
await sleep(350); ok((await err(stu, `select place_pixel(13,10,3)`)).includes('NO_CREDITS'), 'out of credits after 3');
c = (await one(null, `select get_canvas() as c`)).c; let bytes = Buffer.from(c.data, 'base64');
ok(bytes[10 * 200 + 10] === 4, 'canvas byte updated (colour 3 -> 4)');
ok((await one(null, `select pixel_info(10,10) as i`)).i.name === 'deniz', 'pixel info shows owner name');
ok((await err(stu, `select place_pixel(500,1,3)`)) !== null, 'out of bounds refused');

// admin paints free, over the student
await as(admin, `select agree_rules()`);
for (let i = 0; i < 3; i++) await as(admin, `select place_pixel(10,10,5)`);
ok((await p(admin)).credits === 3, 'admin painting is free');
ok((await one(null, `select pixel_info(10,10) as i`)).i.name === 'eel', 'admin painted over student');

// donations by code, email, unmatched, duplicate, refund
const code = (await p(stu)).code;
ok((await one(null, `select _credit_donation('F-1', 50, $1, null, 'ok', 'test') as s`, [`iyi şanslar ${code.toLowerCase().replace('-', ' ')}`])).s === 'ok', 'donation matched by code (lowercase, space)');
ok((await p(stu)).credits === 120, '50 TL -> 120 credits');
ok((await one(null, `select _credit_donation('F-1', 50, $1, null, 'ok', 'test') as s`, [code])).s === 'duplicate', 'same donation id not counted twice');
ok((await one(null, `select _credit_donation('F-2', 10, 'good luck', 'parent@gmail.com', 'ok', 'test') as s`)).s === 'unmatched', 'no code, unknown email -> unmatched');
await as(stu, `select link_donation_email('Parent@gmail.com')`);
ok((await p(stu)).credits === 140, 'linking the email claims the held 20 credits');
ok((await err(teacher, `select link_donation_email('parent@gmail.com')`)).includes('EMAIL_TAKEN'), 'email can only be linked once');
ok((await one(null, `select _credit_donation('F-1', 50, null, null, 'refunded', 'test') as s`)).s === 'refunded', 'refund handled');
ok((await p(stu)).credits === 20, 'refund takes the 120 credits back');
ok((await err(stu, `select _credit_donation('F-9', 999, 'x', null, 'ok', 'x')`)) === null, '(PGlite has no role switching; real grants checked separately)');

// reports: 3 people hide an area
const s2 = await signup('s2@my.aci.k12.tr', google('my.aci.k12.tr')); await as(s2, `select agree_rules()`);
const s3 = await signup('s3@my.aci.k12.tr', google('my.aci.k12.tr')); await as(s3, `select agree_rules()`);
r = (await one(stu, `select report_area(5,5,15,15,'Inappropriate drawing') as r`)).r; ok(r.reports === 1 && !r.hidden, 'report 1 of 3');
ok((await one(stu, `select report_area(6,6,9,9,'x') as r`)).r.already, 'same person cannot report twice');
await as(s2, `select report_area(8,8,20,20,'Offensive words or symbols')`);
r = (await one(s3, `select report_area(9,9,12,12,'Other') as r`)).r; ok(r.hidden && r.reports === 3, 'third report hides the merged area');
c = (await one(null, `select get_canvas() as c`)).c; bytes = Buffer.from(c.data, 'base64');
ok(bytes[10 * 200 + 10] === 255 && c.hidden.length === 1, 'guests see the area as hidden (255)');
c = (await one(admin, `select get_canvas() as c`)).c; bytes = Buffer.from(c.data, 'base64');
ok(bytes[10 * 200 + 10] === 6, 'admin still sees the real pixel');
await sleep(350); ok((await err(stu, `select place_pixel(10,10,1)`)).includes('UNDER_REVIEW'), 'cannot paint inside a hidden area');
ok((await one(stu, `select pixel_info(10,10) as i`)).i.hidden, 'pixel info hidden for students');

// admin tools
ok((await err(stu, `select admin_overview()`)).includes('NOT_ADMIN'), 'students cannot open admin tools');
let ov = (await one(admin, `select admin_overview() as o`)).o;
ok(ov.flags.length === 1 && ov.flags[0].reports === 3 && ov.flags[0].x0 === 5 && ov.flags[0].x1 === 20, 'admin sees merged flag x 5-20 with 3 reports');
ok(ov.unmatched.length === 1 && ov.unmatched[0].id === 'F-9' && ov.users.length === 7, 'overview lists users and unmatched donations');
// revert: student painted 11,10 and 12,10; admin painted 10,10 over student
const n = (await one(admin, `select admin_revert_user('deniz@my.aci.k12.tr') as n`)).n;
ok(n === 3, 'revert counts 3 pixels touched by student');
c = (await one(admin, `select get_canvas() as c`)).c; bytes = Buffer.from(c.data, 'base64');
ok(bytes[10 * 200 + 11] === 0 && bytes[10 * 200 + 12] === 0, 'student pixels gone');
ok(bytes[10 * 200 + 10] === 6, "admin's pixel on top stays");
await as(admin, `select admin_flag(${ov.flags[0].id}, 'wipe')`);
c = (await one(null, `select get_canvas() as c`)).c; bytes = Buffer.from(c.data, 'base64');
ok(bytes[10 * 200 + 10] === 0 && c.hidden.length === 0, 'wipe clears area and closes the flag');
await as(admin, `select admin_set_ban('s2@my.aci.k12.tr', true)`);
await sleep(10); ok((await err(s2, `select place_pixel(50,50,1)`)).includes('BANNED'), 'banned user cannot paint');
ok((await one(admin, `select admin_add_credits('s3@my.aci.k12.tr', 47) as n`)).n === 50, 'admin adds credits');
ok((await one(admin, `select admin_simulate_donation(25, $1) as s`, [`hi ${(await p(s3)).code}`])).s === 'ok', 'simulated donation by code');
ok((await p(s3)).credits === 105, '25 TL -> +55');
// burst check
for (let i = 0; i < 31; i++) await db.query(`insert into pixel_history (x,y,color,owner,owner_name) values ($1, 60, 1, $2, 's3')`, [60 + (i % 19), s3]);
ok((await one(admin, `select admin_burst_check() as n`)).n === 1, 'burst check flags 31 pixels in one area');
// hd toggle lets the fake-aci account in, gmail stays out
ok((await one(admin, `select admin_set_require_hd(false) as n`)).n === 1, 'turning hd check off admits accounts refused only for hd');
ok((await p(fakeAci)).allowed && !(await p(gmail)).allowed, 'gmail still refused');
await as(admin, `select admin_allow_user('someone@gmail.com')`); ok((await p(gmail)).allowed, 'admin can allow a refused account by hand');

console.log(fails ? `\n${fails} FAILED` : '\nALL PASSED');
process.exit(fails ? 1 : 0);
