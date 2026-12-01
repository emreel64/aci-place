-- ============================================================================
-- ACI Place: database setup for Supabase
-- Paste this whole file into Supabase > SQL Editor > New query, and press Run.
-- It is safe to run on a new project. Settings you may want to change are in
-- the "settings" section right below.
-- ============================================================================

-- ---------------------------------------------------------------- settings
create table if not exists public.settings (
  key   text primary key,
  value jsonb not null
);
insert into public.settings (key, value) values
  ('allowed_domains', '["my.aci.k12.tr", "aci.k12.tr"]'),  -- students, staff
  ('admins',          '["eel28@my.aci.k12.tr"]'),            -- club admins (lowercase)
  ('require_hd',      'true'),   -- only accept school-managed Google accounts
  ('start_credits',   '3')       -- free credits for every new account
on conflict (key) do nothing;

create or replace function public._setting(k text) returns jsonb
language sql stable security definer set search_path = public
as $$ select value from public.settings where key = k $$;

-- ---------------------------------------------------------------- tables
create table if not exists public.profiles (
  id              uuid primary key references auth.users(id) on delete cascade,
  email           text not null unique,
  name            text not null,                 -- the part before @, shown on pixels
  hd              text,                          -- Google "hosted domain" of the account
  allowed         boolean not null default false,-- passed the school-account check
  reject_reason   text,
  signup_meta     jsonb,                         -- what Google sent, for troubleshooting
  is_admin        boolean not null default false,
  banned          boolean not null default false,
  credits         integer not null default 0 check (credits >= 0),
  code            text not null unique,          -- donation code, e.g. ACI-7F3K
  donation_email  text unique,                   -- optional second email for matching
  agreed_rules_at timestamptz,
  last_place_at   timestamptz,
  created_at      timestamptz not null default now()
);

-- the whole canvas as one byte per pixel: 0 = blank, 1..16 = colour index + 1
create table if not exists public.canvas (
  id   int primary key default 1 check (id = 1),
  w    int not null,
  h    int not null,
  data bytea not null
);
insert into public.canvas (id, w, h, data)
values (1, 200, 200, decode(repeat('00', 200 * 200), 'hex'))
on conflict (id) do nothing;

-- current owner of each painted pixel (blank pixels have no row)
create table if not exists public.pixels (
  x          smallint not null,
  y          smallint not null,
  color      smallint not null,
  owner      uuid references public.profiles(id) on delete set null,
  owner_name text,
  placed_at  timestamptz not null default now(),
  primary key (x, y)
);

-- every placement, wipe and undo, so a user's pixels can be reverted
create table if not exists public.pixel_history (
  id         bigserial primary key,
  x          smallint not null,
  y          smallint not null,
  color      smallint not null,            -- -1 means wiped to blank
  owner      uuid,
  owner_name text,
  placed_at  timestamptz not null default now(),
  undone     boolean not null default false
);
create index if not exists pixel_history_xy on public.pixel_history (x, y, id desc);
create index if not exists pixel_history_owner on public.pixel_history (owner) where not undone;
create index if not exists pixel_history_time on public.pixel_history (placed_at);

create table if not exists public.flags (
  id         bigserial primary key,
  x0 smallint not null, y0 smallint not null, x1 smallint not null, y1 smallint not null,
  hidden     boolean not null default false,
  resolved   boolean not null default false,
  reasons    text[] not null default '{}',
  suspects   uuid[] not null default '{}',
  created_at timestamptz not null default now()
);

create table if not exists public.reports (
  id         bigserial primary key,
  flag_id    bigint not null references public.flags(id) on delete cascade,
  reporter   uuid not null references public.profiles(id) on delete cascade,
  reason     text,
  created_at timestamptz not null default now(),
  unique (flag_id, reporter)
);

create table if not exists public.donations (
  id         text primary key,             -- PUB-<number> from the public Fonzip feed, SIM-... for tests
  amount     numeric,                      -- null while the amount is unknown (status review)
  message    text,
  email      text,
  status     text not null,                -- ok | review | refunded
  user_id    uuid references public.profiles(id) on delete set null,
  credits    integer not null default 0,
  source     text,
  created_at timestamptz not null default now()
);

alter table public.donations alter column amount drop not null;

-- where the Fonzip checker left off: how many donations and how much in total
create table if not exists public.fonzip_state (
  id         int primary key default 1 check (id = 1),
  last_count int not null,
  last_total numeric not null,
  last_run   timestamptz,
  last_note  text
);

create table if not exists public.activity (
  id    bigserial primary key,
  at    timestamptz not null default now(),
  actor uuid,
  text  text not null
);

-- ---------------------------------------------------------------- row level security
-- Everything is locked down. The site reads and writes only through the
-- functions below, which check who is asking. The one exception: anyone can
-- read the pixels table, so live updates can reach every viewer.
alter table public.settings      enable row level security;
alter table public.profiles      enable row level security;
alter table public.canvas        enable row level security;
alter table public.pixels        enable row level security;
alter table public.pixel_history enable row level security;
alter table public.flags         enable row level security;
alter table public.reports       enable row level security;
alter table public.donations     enable row level security;
alter table public.activity      enable row level security;
alter table public.fonzip_state  enable row level security;

drop policy if exists "anyone can read pixels" on public.pixels;
create policy "anyone can read pixels" on public.pixels for select to anon, authenticated using (true);
drop policy if exists "read own profile" on public.profiles;
create policy "read own profile" on public.profiles for select to authenticated using (id = auth.uid());

-- live updates for the canvas
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'pixels') then
    alter publication supabase_realtime add table public.pixels;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers (internal)
create or replace function public._log(p_actor uuid, p_text text) returns void
language sql security definer set search_path = public
as $$ insert into public.activity (actor, text) values (p_actor, p_text) $$;

create or replace function public._me() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  if not found then raise exception 'NOT_SIGNED_IN'; end if;
  if not p.allowed then raise exception 'NOT_ALLOWED'; end if;
  return p;
end $$;

create or replace function public._admin() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles;
begin
  p := public._me();
  if not p.is_admin then raise exception 'NOT_ADMIN'; end if;
  return p;
end $$;

create or replace function public._uid_by_email(p_email text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare u uuid;
begin
  select id into u from public.profiles where email = lower(trim(p_email));
  if u is null then raise exception 'NO_SUCH_USER'; end if;
  return u;
end $$;

-- write one pixel to the cache tables (history is written by the caller)
create or replace function public._set_px(px int, py int, pcolor int, powner uuid, pname text, pat timestamptz)
returns void language plpgsql security definer set search_path = public as $$
declare cw int;
begin
  select w into cw from public.canvas where id = 1;
  if pcolor < 0 then
    delete from public.pixels where x = px and y = py;
  else
    insert into public.pixels (x, y, color, owner, owner_name, placed_at)
    values (px, py, pcolor, powner, pname, coalesce(pat, now()))
    on conflict (x, y) do update
      set color = excluded.color, owner = excluded.owner, owner_name = excluded.owner_name, placed_at = excluded.placed_at;
  end if;
  update public.canvas set data = set_byte(data, py * cw + px, greatest(pcolor, -1) + 1) where id = 1;
end $$;

-- rebuild one pixel from its history (after an undo)
create or replace function public._rebuild_px(px int, py int) returns void
language plpgsql security definer set search_path = public as $$
declare h public.pixel_history;
begin
  select * into h from public.pixel_history where x = px and y = py and not undone order by id desc limit 1;
  if not found then perform public._set_px(px, py, -1, null, null, null);
  else perform public._set_px(px, py, h.color, h.owner, h.owner_name, h.placed_at);
  end if;
end $$;

-- merge a rectangle into an overlapping open flag, or start a new one
create or replace function public._flag_for(ax0 int, ay0 int, ax1 int, ay1 int) returns public.flags
language plpgsql security definer set search_path = public as $$
declare f public.flags;
begin
  select * into f from public.flags
   where not resolved and x0 <= ax1 and ax0 <= x1 and y0 <= ay1 and ay0 <= y1
   order by id limit 1 for update;
  if found then
    update public.flags set x0 = least(x0, ax0), y0 = least(y0, ay0), x1 = greatest(x1, ax1), y1 = greatest(y1, ay1)
     where id = f.id returning * into f;
  else
    insert into public.flags (x0, y0, x1, y1) values (ax0, ay0, ax1, ay1) returning * into f;
  end if;
  return f;
end $$;

-- credits for a donation in TL: 2 per TL, +10% from 25, +20% from 50, +30% from 100
create or replace function public.credits_for(amount numeric) returns integer
language sql immutable as $$
  select floor(amount * 2 * (1 + case when amount >= 100 then 0.3 when amount >= 50 then 0.2
                                      when amount >= 25 then 0.1 else 0 end))::int
$$;

-- find the account a donation code belongs to, anywhere in a message
create or replace function public._owner_of_code(p_message text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare m text; u uuid;
begin
  m := substring(upper(coalesce(p_message, '')) from 'ACI[- ]?([A-HJKMNP-Z2-9]{4})(?![A-Z0-9])');
  if m is null then return null; end if;
  select id into u from public.profiles where code = 'ACI-' || m;
  return u;
end $$;

-- Add (or take back) credits for one donation. Called by the Fonzip function
-- with the service key, and by the admin "simulate" button. Safe to call twice.
create or replace function public._credit_donation(p_id text, p_amount numeric, p_message text, p_email text, p_status text, p_source text)
returns text language plpgsql security definer set search_path = public as $$
declare d public.donations; u uuid; cr int;
begin
  if p_status = 'refunded' then
    select * into d from public.donations where id = p_id for update;
    if not found or d.status <> 'ok' then return 'nothing_to_refund'; end if;
    update public.donations set status = 'refunded' where id = p_id;
    if d.user_id is not null then
      update public.profiles set credits = greatest(0, credits - d.credits) where id = d.user_id;
    end if;
    perform public._log(d.user_id, format('Refund of donation %s: %s credits taken back', p_id, d.credits));
    return 'refunded';
  end if;
  if exists (select 1 from public.donations where id = p_id) then return 'duplicate'; end if;
  if p_amount is not null and p_amount <= 0 then return 'bad_amount'; end if;
  u := public._owner_of_code(p_message);
  if u is null and p_email is not null then
    select id into u from public.profiles
     where email = lower(trim(p_email)) or donation_email = lower(trim(p_email)) limit 1;
  end if;
  if p_amount is null then   -- amount hidden and could not be worked out: an admin fills it in
    insert into public.donations (id, amount, message, email, status, user_id, credits, source)
    values (p_id, null, p_message, lower(trim(p_email)), 'review', u, 0, p_source);
    perform public._log(u, format('Donation %s needs review: amount unknown, message "%s"', p_id, coalesce(p_message, '')));
    return 'review';
  end if;
  cr := public.credits_for(p_amount);
  insert into public.donations (id, amount, message, email, status, user_id, credits, source)
  values (p_id, p_amount, p_message, lower(trim(p_email)), 'ok', u, cr, p_source);
  if u is null then
    perform public._log(null, format('Unmatched donation %s: %s TL, message "%s"', p_id, p_amount, coalesce(p_message, '')));
    return 'unmatched';
  end if;
  update public.profiles set credits = credits + cr where id = u;
  perform public._log(u, format('%s TL donation (%s) -> %s credits to %s', p_amount, p_id, cr,
                               (select email from public.profiles where id = u)));
  return 'ok';
end $$;

-- ---------------------------------------------------------------- new accounts
-- Runs when someone signs in with Google for the first time. Anyone can create
-- a login, but only school accounts are marked "allowed"; everyone else can
-- only watch. Rejected sign-ins show up in the admin panel with the reason.
create or replace function public._handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  em  text := lower(new.email);
  dom text := lower(split_part(new.email, '@', 2));
  hd  text := lower(coalesce(new.raw_user_meta_data ->> 'hd', new.raw_user_meta_data -> 'custom_claims' ->> 'hd'));
  doms text[] := array(select jsonb_array_elements_text(public._setting('allowed_domains')));
  ok  boolean := true; why text; c text;
begin
  if not (dom = any(doms)) then ok := false; why := 'not an ACI email address';
  elsif coalesce(new.raw_user_meta_data ->> 'email_verified', 'true') = 'false' then ok := false; why := 'email not verified by Google';
  elsif public._setting('require_hd') = 'true'::jsonb and (hd is null or not (hd = any(doms))) then
    ok := false; why := 'not a school-managed Google account (no school hd)';
  end if;
  loop
    c := 'ACI-' || (select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1), '')
                    from generate_series(1, 4));
    exit when not exists (select 1 from public.profiles where code = c);
  end loop;
  insert into public.profiles (id, email, name, hd, allowed, reject_reason, signup_meta, is_admin, credits, code)
  values (new.id, em, split_part(em, '@', 1), hd, ok, why, new.raw_user_meta_data,
          ok and em in (select jsonb_array_elements_text(public._setting('admins'))),
          case when ok then (public._setting('start_credits'))::text::int else 0 end, c);
  perform public._log(new.id, case when ok then em || ' joined' else em || ' was refused: ' || why end);
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public._handle_new_user();

-- ---------------------------------------------------------------- public functions
-- the canvas for anyone, with areas under review blanked out for non-admins
create or replace function public.get_canvas() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.canvas; d bytea; f record; admin boolean; hid jsonb := '[]';
begin
  select * into c from public.canvas where id = 1;
  d := c.data;
  select coalesce(is_admin, false) into admin from public.profiles where id = auth.uid() and allowed;
  for f in select * from public.flags where hidden and not resolved loop
    hid := hid || jsonb_build_array(jsonb_build_array(f.x0, f.y0, f.x1, f.y1));
    if not coalesce(admin, false) then
      for yy in f.y0..f.y1 loop for xx in f.x0..f.x1 loop
        d := set_byte(d, yy * c.w + xx, 255);   -- 255 = hidden
      end loop; end loop;
    end if;
  end loop;
  return jsonb_build_object('w', c.w, 'h', c.h, 'data', replace(encode(d, 'base64'), E'\n', ''),
    'hidden', hid, 'raised', (select coalesce(sum(amount), 0) from public.donations where status = 'ok'));
end $$;

create or replace function public.pixel_info(px int, py int) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p public.pixels; admin boolean;
begin
  select coalesce(is_admin, false) into admin from public.profiles where id = auth.uid() and allowed;
  if not coalesce(admin, false) and exists (select 1 from public.flags where hidden and not resolved
       and px between x0 and x1 and py between y0 and y1) then
    return jsonb_build_object('hidden', true);
  end if;
  select * into p from public.pixels where x = px and y = py;
  if not found then return jsonb_build_object('blank', true); end if;
  return jsonb_build_object('name', p.owner_name, 'mine', p.owner = auth.uid(), 'at', p.placed_at);
end $$;

-- the signed-in user's own account
create or replace function public.me() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  if not found then return null; end if;
  return jsonb_build_object('email', p.email, 'name', p.name, 'allowed', p.allowed, 'reject_reason', p.reject_reason,
    'is_admin', p.is_admin, 'banned', p.banned, 'credits', p.credits, 'code', p.code,
    'donation_email', p.donation_email, 'agreed', p.agreed_rules_at is not null);
end $$;

create or replace function public.agree_rules() returns void
language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  p := public._me();
  update public.profiles set agreed_rules_at = now() where id = p.id and agreed_rules_at is null;
end $$;

create or replace function public.place_pixel(px int, py int, pcolor int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles; cw int; ch int; left_credits int;
begin
  select * into p from public.profiles where id = auth.uid() for update;
  if not found then raise exception 'NOT_SIGNED_IN'; end if;
  if not p.allowed then raise exception 'NOT_ALLOWED'; end if;
  if p.banned then raise exception 'BANNED'; end if;
  if p.agreed_rules_at is null then raise exception 'RULES'; end if;
  select w, h into cw, ch from public.canvas where id = 1;
  if px < 0 or py < 0 or px >= cw or py >= ch then raise exception 'OUT_OF_BOUNDS'; end if;
  if pcolor < 0 or pcolor > 15 then raise exception 'BAD_COLOR'; end if;
  if not p.is_admin then
    if exists (select 1 from public.flags where hidden and not resolved and px between x0 and x1 and py between y0 and y1) then
      raise exception 'UNDER_REVIEW';
    end if;
    if p.credits < 1 then raise exception 'NO_CREDITS'; end if;
    if p.last_place_at > now() - interval '300 milliseconds' then raise exception 'TOO_FAST'; end if;
  end if;
  update public.profiles
     set credits = credits - case when p.is_admin then 0 else 1 end, last_place_at = now()
   where id = p.id returning credits into left_credits;
  insert into public.pixel_history (x, y, color, owner, owner_name) values (px, py, pcolor, p.id, p.name);
  perform public._set_px(px, py, pcolor, p.id, p.name, now());
  return jsonb_build_object('credits', left_credits);
end $$;

create or replace function public.report_area(ax0 int, ay0 int, ax1 int, ay1 int, reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles; f public.flags; cw int; ch int; n int; inserted int;
begin
  p := public._me();
  select w, h into cw, ch from public.canvas where id = 1;
  ax0 := greatest(0, least(ax0, ax1)); ay0 := greatest(0, least(ay0, ay1));
  ax1 := least(cw - 1, greatest(ax0, ax1)); ay1 := least(ch - 1, greatest(ay0, ay1));
  if exists (select 1 from public.reports r join public.flags fl on fl.id = r.flag_id
             where r.reporter = p.id and not fl.resolved and fl.x0 <= ax1 and ax0 <= fl.x1 and fl.y0 <= ay1 and ay0 <= fl.y1) then
    return jsonb_build_object('already', true);
  end if;
  f := public._flag_for(ax0, ay0, ax1, ay1);
  insert into public.reports (flag_id, reporter, reason) values (f.id, p.id, left(reason, 100)) on conflict do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then return jsonb_build_object('already', true); end if;
  if reason is not null and not (left(reason, 100) = any(f.reasons)) then
    update public.flags set reasons = array_append(reasons, left(reason, 100)) where id = f.id;
  end if;
  select count(distinct reporter) into n from public.reports where flag_id = f.id;
  if n >= 3 and not f.hidden then
    update public.flags set hidden = true where id = f.id;
    perform public._log(null, format('Area x %s-%s, y %s-%s hidden after %s reports', f.x0, f.x1, f.y0, f.y1, n));
  end if;
  return jsonb_build_object('reports', n, 'hidden', n >= 3 or f.hidden);
end $$;

create or replace function public.link_donation_email(p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles; e text := lower(trim(p_email)); claimed int := 0; d record;
begin
  p := public._me();
  if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'BAD_EMAIL'; end if;
  if exists (select 1 from public.profiles where (email = e or donation_email = e) and id <> p.id) then
    raise exception 'EMAIL_TAKEN';
  end if;
  update public.profiles set donation_email = e where id = p.id;
  for d in select * from public.donations where email = e and user_id is null and status = 'ok' for update loop
    update public.donations set user_id = p.id where id = d.id;
    claimed := claimed + d.credits;
  end loop;
  if claimed > 0 then
    update public.profiles set credits = credits + claimed where id = p.id;
    perform public._log(p.id, format('%s linked %s and claimed %s credits', p.email, e, claimed));
  end if;
  return jsonb_build_object('claimed', claimed);
end $$;

-- ---------------------------------------------------------------- admin functions
create or replace function public.admin_overview() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a public.profiles;
begin
  a := public._admin();
  return jsonb_build_object(
    'users', (select coalesce(jsonb_agg(jsonb_build_object('email', u.email, 'code', u.code, 'credits', u.credits,
                'is_admin', u.is_admin, 'banned', u.banned, 'allowed', u.allowed, 'reject_reason', u.reject_reason,
                'hd', u.hd, 'donation_email', u.donation_email,
                'pixels', (select count(*) from public.pixels px where px.owner = u.id)) order by u.created_at desc), '[]')
              from public.profiles u),
    'flags', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'x0', f.x0, 'y0', f.y0, 'x1', f.x1, 'y1', f.y1,
                'hidden', f.hidden, 'reasons', f.reasons,
                'reports', (select count(*) from public.reports r where r.flag_id = f.id),
                'suspects', (select coalesce(jsonb_agg(s.email), '[]') from public.profiles s where s.id = any(f.suspects)))
                order by f.id), '[]')
              from public.flags f where not f.resolved),
    'unmatched', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'amount', d.amount, 'message', d.message,
                'email', d.email, 'at', d.created_at, 'status', d.status,
                'user', (select email from public.profiles p where p.id = d.user_id)) order by d.created_at desc), '[]')
              from public.donations d where (d.user_id is null and d.status = 'ok') or d.status = 'review'),
    'fonzip', (select to_jsonb(f) from public.fonzip_state f where id = 1),
    'activity', (select coalesce(jsonb_agg(jsonb_build_object('at', t.at, 'text', t.text) order by t.id desc), '[]')
              from (select * from public.activity order by id desc limit 150) t),
    'raised', (select coalesce(sum(amount), 0) from public.donations where status = 'ok'),
    'require_hd', public._setting('require_hd'));
end $$;

create or replace function public.admin_wipe_rect(ax0 int, ay0 int, ax1 int, ay1 int) returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; px record; n int := 0;
begin
  a := public._admin();
  for px in select x, y from public.pixels where x between ax0 and ax1 and y between ay0 and ay1 loop
    insert into public.pixel_history (x, y, color, owner, owner_name) values (px.x, px.y, -1, a.id, '(wiped)');
    perform public._set_px(px.x, px.y, -1, null, null, null);
    n := n + 1;
  end loop;
  update public.flags set resolved = true where not resolved and x0 >= ax0 and x1 <= ax1 and y0 >= ay0 and y1 <= ay1;
  perform public._log(a.id, format('%s wiped %s pixels in x %s-%s, y %s-%s', a.email, n, ax0, ax1, ay0, ay1));
  return n;
end $$;

create or replace function public.admin_hide_rect(ax0 int, ay0 int, ax1 int, ay1 int) returns void
language plpgsql security definer set search_path = public as $$
declare a public.profiles; f public.flags;
begin
  a := public._admin();
  f := public._flag_for(ax0, ay0, ax1, ay1);
  update public.flags set hidden = true,
    reasons = case when 'hidden by admin' = any(reasons) then reasons else array_append(reasons, 'hidden by admin') end
   where id = f.id;
  perform public._log(a.id, format('%s hid x %s-%s, y %s-%s', a.email, f.x0, f.x1, f.y0, f.y1));
end $$;

create or replace function public.admin_flag(p_id bigint, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare a public.profiles; f public.flags;
begin
  a := public._admin();
  select * into f from public.flags where id = p_id;
  if not found then raise exception 'NO_SUCH_FLAG'; end if;
  if p_action = 'hide' then update public.flags set hidden = true where id = p_id;
  elsif p_action = 'unhide' then update public.flags set hidden = false where id = p_id;
  elsif p_action = 'dismiss' then update public.flags set resolved = true, hidden = false where id = p_id;
  elsif p_action = 'wipe' then perform public.admin_wipe_rect(f.x0, f.y0, f.x1, f.y1);
                               update public.flags set resolved = true where id = p_id;
  else raise exception 'BAD_ACTION'; end if;
  perform public._log(a.id, format('%s: %s on flag %s', a.email, p_action, p_id));
end $$;

create or replace function public.admin_revert_user(p_email text) returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; u uuid := public._uid_by_email(p_email); c record; n int := 0;
begin
  a := public._admin();
  for c in select distinct x, y from public.pixel_history where owner = u and not undone loop
    update public.pixel_history set undone = true where owner = u and not undone and x = c.x and y = c.y;
    perform public._rebuild_px(c.x, c.y);
    n := n + 1;
  end loop;
  update public.flags set suspects = array_remove(suspects, u);
  perform public._log(a.id, format('%s reverted %s pixels by %s', a.email, n, lower(p_email)));
  return n;
end $$;

create or replace function public.admin_set_ban(p_email text, p_banned boolean) returns void
language plpgsql security definer set search_path = public as $$
declare a public.profiles; u uuid := public._uid_by_email(p_email);
begin
  a := public._admin();
  update public.profiles set banned = p_banned where id = u;
  perform public._log(a.id, format('%s %s %s', a.email, case when p_banned then 'banned' else 'unbanned' end, lower(p_email)));
end $$;

create or replace function public.admin_add_credits(p_email text, p_n int) returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; u uuid := public._uid_by_email(p_email); total int;
begin
  a := public._admin();
  update public.profiles set credits = greatest(0, credits + p_n) where id = u returning credits into total;
  perform public._log(a.id, format('%s gave %s credits to %s', a.email, p_n, lower(p_email)));
  return total;
end $$;

-- make someone a club admin, or take it away. You can't remove the last admin.
create or replace function public.admin_set_admin(p_email text, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare a public.profiles; u uuid := public._uid_by_email(p_email); e text := lower(trim(p_email));
begin
  a := public._admin();
  if not p_on and (select count(*) from public.profiles where is_admin and id <> u) = 0 then
    raise exception 'LAST_ADMIN';
  end if;
  update public.profiles set is_admin = p_on, allowed = allowed or p_on, reject_reason = case when p_on then null else reject_reason end where id = u;
  update public.settings set value = case
      when p_on then (select coalesce(jsonb_agg(distinct x), '[]') from jsonb_array_elements_text(value || to_jsonb(e)) x)
      else value - e end
   where key = 'admins';
  perform public._log(a.id, format('%s %s admin rights for %s', a.email, case when p_on then 'gave' else 'removed' end, e));
end $$;

-- let in someone the school-account check refused (for example a teacher)
create or replace function public.admin_allow_user(p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare a public.profiles; u uuid := public._uid_by_email(p_email);
begin
  a := public._admin();
  update public.profiles
     set allowed = true, reject_reason = null,
         credits = case when allowed then credits else (public._setting('start_credits'))::text::int end
   where id = u;
  perform public._log(a.id, format('%s allowed %s', a.email, lower(p_email)));
end $$;

-- turn the school-managed (hd) check on or off. Turning it off also lets in
-- everyone who was refused only because of it.
create or replace function public.admin_set_require_hd(p_on boolean) returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; n int := 0;
begin
  a := public._admin();
  update public.settings set value = to_jsonb(p_on) where key = 'require_hd';
  if not p_on then
    update public.profiles set allowed = true, reject_reason = null,
           credits = (public._setting('start_credits'))::text::int
     where not allowed and reject_reason like 'not a school-managed%';
    get diagnostics n = row_count;
  end if;
  perform public._log(a.id, format('%s turned the school-account (hd) check %s', a.email, case when p_on then 'on' else 'off' end));
  return n;
end $$;

create or replace function public.admin_burst_check() returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; b record; f public.flags; n int := 0; why text;
begin
  a := public._admin();
  for b in select (x / 20) * 20 as tx, (y / 20) * 20 as ty, owner, max(owner_name) as nm, count(*) as c
             from public.pixel_history
            where not undone and color >= 0 and placed_at > now() - interval '10 minutes'
            group by 1, 2, 3 having count(*) >= 30 loop
    f := public._flag_for(b.tx, b.ty, b.tx + 19, b.ty + 19);
    why := format('burst: %s placed %s pixels in 10 min', b.nm, b.c);
    if not (why = any(f.reasons)) then
      update public.flags set reasons = array_append(reasons, why),
             suspects = case when b.owner = any(suspects) then suspects else array_append(suspects, b.owner) end
       where id = f.id;
      n := n + 1;
    end if;
  end loop;
  perform public._log(a.id, format('Burst check: %s new flags', n));
  return n;
end $$;

-- test button in the admin panel: pretend Fonzip reported a donation
create or replace function public.admin_simulate_donation(p_amount numeric, p_message text) returns text
language plpgsql security definer set search_path = public as $$
declare a public.profiles;
begin
  a := public._admin();
  return public._credit_donation('SIM-' || floor(extract(epoch from clock_timestamp()) * 1000)::text || '-' || floor(random() * 1000)::text,
                                 p_amount, p_message, null, 'ok', 'simulated by ' || a.email);
end $$;

-- finish a donation by hand: give it to someone and/or fill in a hidden amount
create or replace function public.admin_resolve_donation(p_id text, p_email text, p_amount numeric) returns integer
language plpgsql security definer set search_path = public as $$
declare a public.profiles; d public.donations; u uuid; amt numeric; cr int;
begin
  a := public._admin();
  select * into d from public.donations where id = p_id and (status = 'review' or (status = 'ok' and user_id is null)) for update;
  if not found then raise exception 'NO_SUCH_DONATION'; end if;
  u := case when coalesce(trim(p_email), '') = '' then d.user_id else public._uid_by_email(p_email) end;
  if u is null then raise exception 'NO_SUCH_USER'; end if;
  amt := coalesce(p_amount, d.amount);
  if amt is null or amt <= 0 then raise exception 'NEED_AMOUNT'; end if;
  cr := public.credits_for(amt);
  update public.donations set user_id = u, amount = amt, credits = cr, status = 'ok' where id = p_id;
  update public.profiles set credits = credits + cr where id = u;
  perform public._log(a.id, format('%s gave donation %s (%s TL, %s credits) to %s', a.email, p_id, amt, cr,
                                   (select email from public.profiles where id = u)));
  return cr;
end $$;

-- old name, kept so nothing breaks
create or replace function public.admin_assign_donation(p_id text, p_email text) returns void
language sql security definer set search_path = public as $$ select public.admin_resolve_donation(p_id, p_email, null) $$;

-- ---------------------------------------------------------------- Fonzip public feed
-- The fonzip-poll function reads the campaign's public donor list every minute and
-- passes the donation count, the total in TL and the newest entries here.
-- Entries are newest first: [{"message": "...", "amount": 50 or null}, ...]
-- New donations are numbered PUB-<n> by their position in the count, so the same
-- donation is never counted twice. A hidden amount is worked out from how much the
-- total went up; if that isn't possible the donation goes to "needs review".
create or replace function public._fonzip_sync(p_count int, p_total numeric, p_entries jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare st public.fonzip_state; k int; delta numeric; known numeric := 0; hidden_n int := 0;
        e jsonb; amt numeric; res text; out jsonb := '[]'; j int; avail int;
begin
  select * into st from public.fonzip_state where id = 1 for update;
  if not found then    -- first run: older donations happened before the site, don't credit them
    insert into public.fonzip_state (id, last_count, last_total, last_run, last_note)
    values (1, p_count, p_total, now(), 'started');
    perform public._log(null, format('Fonzip checker started: %s donations, %s TL so far', p_count, p_total));
    return jsonb_build_object('started', true);
  end if;
  k := p_count - st.last_count;
  delta := p_total - st.last_total;
  if k <= 0 then
    if k < 0 or delta < 0 then
      perform public._log(null, format('Fonzip: donations went from %s to %s and total from %s to %s TL. A donation may have been refunded; check by hand.',
                                       st.last_count, p_count, st.last_total, p_total));
      update public.fonzip_state set last_count = p_count, last_total = p_total, last_run = now(), last_note = 'went down' where id = 1;
    else
      update public.fonzip_state set last_run = now(), last_note = 'no new donations' where id = 1;
    end if;
    return jsonb_build_object('new', 0);
  end if;
  avail := least(k, jsonb_array_length(coalesce(p_entries, '[]')));
  for j in 0 .. avail - 1 loop
    e := p_entries -> j;
    if jsonb_typeof(e -> 'amount') = 'number' then known := known + (e ->> 'amount')::numeric; else hidden_n := hidden_n + 1; end if;
  end loop;
  hidden_n := hidden_n + (k - avail);   -- entries we couldn't read count as hidden
  for j in 0 .. avail - 1 loop
    e := p_entries -> j;
    amt := case when jsonb_typeof(e -> 'amount') = 'number' then (e ->> 'amount')::numeric
                when hidden_n = 1 and delta - known > 0 then delta - known
                else null end;
    res := public._credit_donation('PUB-' || (st.last_count + k - j)::text, amt, e ->> 'message', null, 'ok', 'fonzip public feed');
    out := out || jsonb_build_array(jsonb_build_object('id', 'PUB-' || (st.last_count + k - j)::text, 'amount', amt, 'result', res));
  end loop;
  update public.fonzip_state set last_count = p_count, last_total = p_total, last_run = now(),
         last_note = format('%s new', k) where id = 1;
  return jsonb_build_object('new', k, 'done', out);
end $$;

-- ---------------------------------------------------------------- permissions
-- Supabase lets anon/authenticated call every new function by default, so
-- take that away from the internal ones and grant only what the site needs.
do $$ declare fn text; begin
  for fn in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname like '\_%' loop
    execute format('revoke execute on function %s from public', fn);
    begin execute format('revoke execute on function %s from anon, authenticated', fn); exception when undefined_object then null; end;
  end loop;
end $$;
do $$ begin
  grant execute on function public._credit_donation(text, numeric, text, text, text, text) to service_role;
  grant execute on function public._fonzip_sync(int, numeric, jsonb) to service_role;
exception when undefined_object then null; end $$;

revoke execute on function public.get_canvas(), public.pixel_info(int, int) from public;
revoke execute on function public.me(), public.agree_rules(), public.place_pixel(int, int, int),
  public.report_area(int, int, int, int, text), public.link_donation_email(text) from public;
do $$ begin
  grant execute on function public.get_canvas(), public.pixel_info(int, int) to anon, authenticated;
  grant execute on function public.me(), public.agree_rules(), public.place_pixel(int, int, int),
    public.report_area(int, int, int, int, text), public.link_donation_email(text) to authenticated;
  grant execute on function public.admin_overview(), public.admin_wipe_rect(int, int, int, int),
    public.admin_hide_rect(int, int, int, int), public.admin_flag(bigint, text), public.admin_revert_user(text),
    public.admin_set_ban(text, boolean), public.admin_set_admin(text, boolean), public.admin_add_credits(text, int), public.admin_allow_user(text),
    public.admin_set_require_hd(boolean), public.admin_burst_check(), public.admin_simulate_donation(numeric, text),
    public.admin_assign_donation(text, text), public.admin_resolve_donation(text, text, numeric) to authenticated;
exception when undefined_object then null; end $$;
