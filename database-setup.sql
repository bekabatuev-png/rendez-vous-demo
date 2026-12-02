-- Rendez-vous · full database setup. Paste into Supabase → SQL Editor → Run. Safe to run again.
do $$ begin
  if to_regclass('public.friendships') is not null then
    drop function if exists public.list_friends(); drop function if exists public.friends_locations(); drop function if exists public.friend_suggestions();
  end if;
end $$;

-- ════════ 001_schema ════════
-- ════════════════════════════════════════════════════════════════════
-- Invisible Map · 001 · base schema, RLS and moderation queue
-- Run once in Supabase → SQL Editor.
-- ════════════════════════════════════════════════════════════════════

create extension if not exists pgcrypto;

create table if not exists public.map_pins (
  id          uuid primary key default gen_random_uuid(),
  -- numeric(…,3) rounds to 3 decimals (~110 m) even if a client sends more.
  latitude    numeric(6,3) not null check (latitude  between  -90 and  90),
  longitude   numeric(7,3) not null check (longitude between -180 and 180),
  city        text not null check (city in ('dushanbe', 'us_city')),
  emotion     text not null check (emotion in ('joy','calm','loneliness','fear','inspiration','anger')),
  story       text not null check (char_length(btrim(story)) between 1 and 280),
  language    text not null check (language in ('tg','ru','en')),
  is_approved boolean not null default false,
  created_at  timestamptz not null default now()
);

create index if not exists map_pins_public_idx
  on public.map_pins (city, created_at desc)
  where is_approved;

create index if not exists map_pins_queue_idx
  on public.map_pins (created_at)
  where not is_approved;

-- ── Row Level Security ───────────────────────────────────────────────
alter table public.map_pins enable row level security;

-- Table privileges: public roles may only SELECT and INSERT a fixed set of
-- columns. They cannot set is_approved or created_at at all, and have no
-- UPDATE/DELETE privilege.
revoke all on public.map_pins from anon, authenticated;
grant select on public.map_pins to anon, authenticated;
grant insert (id, latitude, longitude, city, emotion, story, language)
  on public.map_pins to anon, authenticated;

drop policy if exists "Public can read approved pins" on public.map_pins;
create policy "Public can read approved pins"
  on public.map_pins for select
  to anon, authenticated
  using (is_approved = true);

drop policy if exists "Public can submit pins for moderation" on public.map_pins;
create policy "Public can submit pins for moderation"
  on public.map_pins for insert
  to anon, authenticated
  with check (is_approved = false);

-- No UPDATE / DELETE policies → only the service role (dashboard / server)
-- can approve, edit or delete rows.

-- ════════ 002_ai_analysis ════════
-- ════════════════════════════════════════════════════════════════════
-- Invisible Map · 002 · AI analysis columns
-- Run after 001_schema.sql.
--
-- Only derived, non-identifying fields are stored. The raw model response
-- is never saved. The service role writes these columns; public roles can
-- read them on approved rows only (same RLS select policy as before).
-- ════════════════════════════════════════════════════════════════════

alter table public.map_pins
  add column if not exists ai_primary_emotion text
    check (ai_primary_emotion in ('joy','calm','loneliness','fear','inspiration','anger')),
  add column if not exists ai_themes text[]
    check (
      ai_themes is null or (
        cardinality(ai_themes) <= 3 and
        ai_themes <@ array['family','school','friendship','safety','nature','home','transport',
                           'sports','culture_religion','food','technology','future','community',
                           'identity']::text[]
      )
    ),
  add column if not exists ai_summary text
    check (ai_summary is null or char_length(ai_summary) <= 200),
  add column if not exists ai_language text
    check (ai_language in ('tg','ru','en','other')),
  add column if not exists ai_model text,
  add column if not exists ai_analyzed_at timestamptz,
  add column if not exists ai_error text
    check (ai_error is null or char_length(ai_error) <= 200);

-- Approved rows still waiting for analysis (used by the backlog job).
-- Rows with ai_error set are skipped until a moderator resets them.
create index if not exists map_pins_ai_queue_idx
  on public.map_pins (created_at)
  where is_approved and ai_analyzed_at is null and ai_error is null;

-- Dashboard filters by city on approved rows.
create index if not exists map_pins_ai_city_idx
  on public.map_pins (city)
  where is_approved and ai_analyzed_at is not null;

-- Public roles: still no UPDATE privilege, so they cannot write AI columns.
-- (Column INSERT grants from 001 do not include any ai_* column.)

-- ════════ 004_auth ════════
-- ════════════════════════════════════════════════════════════════════
-- Invisible Map · 004 · accounts (Apple / Google / email code)
-- Run after 001 and 002.
--
-- What changes:
--   • Only signed-in users can add pins. Each pin records its author
--     (user_id) so the 3-per-day limit is enforced by the database,
--     not only by the browser.
--   • user_id is NEVER readable by the public or by other users: column
--     privileges exclude it. Pins on the map stay anonymous.
--   • A signed-in user can read their own pins, including ones still
--     waiting for review, on any device.
-- ════════════════════════════════════════════════════════════════════

alter table public.map_pins
  add column if not exists user_id uuid default auth.uid()
    references auth.users (id) on delete cascade;

create index if not exists map_pins_user_recent_idx
  on public.map_pins (user_id, created_at desc);

-- ── Server-side rate limit ───────────────────────────────────────────
-- SECURITY DEFINER so it can count the caller's unapproved pins, which RLS
-- would otherwise hide. It only ever counts rows of auth.uid().
create or replace function public.pins_in_last_day()
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int
  from public.map_pins
  where user_id = auth.uid()
    and created_at > now() - interval '24 hours';
$$;

revoke all on function public.pins_in_last_day() from public;
grant execute on function public.pins_in_last_day() to authenticated;

-- ── Column privileges: hide user_id from everyone but the server ────
revoke all on public.map_pins from anon, authenticated;

grant select (id, latitude, longitude, city, emotion, story, language, is_approved, created_at,
              ai_primary_emotion, ai_themes, ai_summary, ai_language)
  on public.map_pins to anon, authenticated;

-- Signed-in users insert these columns only; user_id is filled by its
-- default (auth.uid()), is_approved by its default (false).
grant insert (id, latitude, longitude, city, emotion, story, language)
  on public.map_pins to authenticated;

-- ── Policies ─────────────────────────────────────────────────────────
drop policy if exists "Public can submit pins for moderation" on public.map_pins;
drop policy if exists "Signed-in users submit pins for moderation" on public.map_pins;
create policy "Signed-in users submit pins for moderation"
  on public.map_pins for insert
  to authenticated
  with check (
    is_approved = false
    and user_id = auth.uid()
    and public.pins_in_last_day() < 3
  );

drop policy if exists "Users read their own pins" on public.map_pins;
create policy "Users read their own pins"
  on public.map_pins for select
  to authenticated
  using (user_id = auth.uid());

-- "Public can read approved pins" from 001 stays as is.

-- Users may delete their own pins (right to remove what they shared).
drop policy if exists "Users delete their own pins" on public.map_pins;
create policy "Users delete their own pins"
  on public.map_pins for delete
  to authenticated
  using (user_id = auth.uid());
grant delete on public.map_pins to authenticated;

-- ════════ 005_chat ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 005 · public chat rooms (World, Dushanbe, USA)
-- Run after 004_auth.sql.
--
-- Safety design (the users are teenagers):
--   • Public rooms only. No private messages between strangers.
--   • Everyone posts under a random, server-assigned nickname
--     ("Calm Snow Leopard 42"); real names, emails and user ids are never
--     shown. Nobody can choose or fake a nickname.
--   • The server blocks emails, links and phone numbers, and limits each
--     user to 8 messages per minute.
--   • Any signed-in user can report a message; 3 reports hide it at once.
--     Moderators see everything in the Supabase dashboard.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.chat_messages (
  id         uuid primary key default gen_random_uuid(),
  room       text not null check (room in ('world', 'dushanbe', 'us_city')),
  handle     text not null check (char_length(handle) between 3 and 40),
  body       text not null check (char_length(btrim(body)) between 1 and 280),
  is_hidden  boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists chat_messages_room_idx on public.chat_messages (room, created_at desc) where not is_hidden;

-- Who wrote what: private, never readable by users.
create table if not exists public.chat_message_authors (
  message_id uuid primary key references public.chat_messages (id) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists chat_authors_recent_idx on public.chat_message_authors (user_id, created_at desc);

-- One anonymous nickname per account, assigned by the server.
create table if not exists public.chat_handles (
  user_id uuid primary key references auth.users (id) on delete cascade,
  handle  text not null unique
);

create table if not exists public.chat_reports (
  message_id uuid not null references public.chat_messages (id) on delete cascade,
  reporter   uuid not null default auth.uid() references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (message_id, reporter)
);

alter table public.chat_messages enable row level security;
alter table public.chat_message_authors enable row level security;
alter table public.chat_handles enable row level security;
alter table public.chat_reports enable row level security;

revoke all on public.chat_messages, public.chat_message_authors, public.chat_handles, public.chat_reports
  from anon, authenticated;

-- Signed-in users read visible messages. Writing happens only through
-- send_chat_message() below, which records the author and enforces limits.
grant select (id, room, handle, body, created_at) on public.chat_messages to authenticated;
drop policy if exists "Read visible messages" on public.chat_messages;
create policy "Read visible messages" on public.chat_messages
  for select to authenticated using (not is_hidden);

grant insert on public.chat_reports to authenticated;
drop policy if exists "Report a message" on public.chat_reports;
create policy "Report a message" on public.chat_reports
  for insert to authenticated with check (reporter = auth.uid());

-- ── Nickname ─────────────────────────────────────────────────────────
create or replace function public.my_chat_handle()
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v text;
  adj text[] := array['Calm','Brave','Kind','Quiet','Bright','Swift','Gentle','Bold','Curious','Happy','Wise','Sunny'];
  ani text[] := array['Snow Leopard','Falcon','Fox','Owl','Deer','Eagle','Otter','Lynx','Panda','Heron','Wolf','Dolphin'];
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select handle into v from chat_handles where user_id = auth.uid();
  while v is null loop
    begin
      v := adj[1 + floor(random() * array_length(adj, 1))::int] || ' ' ||
           ani[1 + floor(random() * array_length(ani, 1))::int] || ' ' ||
           (10 + floor(random() * 90))::int;
      insert into chat_handles (user_id, handle) values (auth.uid(), v);
    exception when unique_violation then
      v := null; -- name taken, try another
    end;
  end loop;
  return v;
end;
$$;
revoke all on function public.my_chat_handle() from public;
grant execute on function public.my_chat_handle() to authenticated;

-- ── Sending ──────────────────────────────────────────────────────────
create or replace function public.send_chat_message(p_room text, p_body text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_recent int;
  v_body text := btrim(p_body);
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if p_room not in ('world', 'dushanbe', 'us_city') then raise exception 'bad_room'; end if;
  if char_length(v_body) not between 1 and 280 then raise exception 'bad_length'; end if;

  select count(*) into v_recent from chat_message_authors
   where user_id = auth.uid() and created_at > now() - interval '1 minute';
  if v_recent >= 8 then raise exception 'rate_limited'; end if;

  if v_body ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
     or v_body ~* '(https?://|www\.)'
     or v_body ~ '\+?\d[\d\s().-]{5,}\d' then
    raise exception 'personal_info';
  end if;

  insert into chat_messages (room, handle, body)
  values (p_room, public.my_chat_handle(), v_body)
  returning id into v_id;
  insert into chat_message_authors (message_id, user_id) values (v_id, auth.uid());
  return v_id;
end;
$$;
revoke all on function public.send_chat_message(text, text) from public;
grant execute on function public.send_chat_message(text, text) to authenticated;

-- ── Reports: 3 reports hide a message immediately ────────────────────
create or replace function public.hide_reported_message()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (select count(*) from chat_reports where message_id = new.message_id) >= 3 then
    update chat_messages set is_hidden = true where id = new.message_id;
  end if;
  return new;
end;
$$;
drop trigger if exists chat_reports_hide on public.chat_reports;
create trigger chat_reports_hide after insert on public.chat_reports
  for each row execute function public.hide_reported_message();

-- ── Live updates ─────────────────────────────────────────────────────
-- New messages are pushed to open chats (Supabase Realtime respects RLS).
do $$
begin
  alter publication supabase_realtime add table public.chat_messages;
exception when duplicate_object then null;
end $$;

-- ════════ 006_friends ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 006 · friends
-- Run after 005_chat.sql.
--
-- How it works:
--   • Every account has a personal friend code (e.g. "K7Q2MX") and an invite
--     link (…/?friend=K7Q2MX). Entering a code or opening the link connects
--     both people at once: no search, no strangers browsing profiles.
--   • Friends see each other's anonymous chat nickname and HOME CITY only
--     (Dushanbe / USA / other). Never a live location, email or real name.
--   • A new code can be generated any time (old one stops working), and a
--     friend can be removed any time. Max 100 friends.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.profiles (
  user_id   uuid primary key references auth.users (id) on delete cascade,
  home_city text not null default 'other' check (home_city in ('dushanbe', 'us_city', 'other'))
);

create table if not exists public.friend_codes (
  user_id uuid primary key references auth.users (id) on delete cascade,
  code    text not null unique check (code ~ '^[A-Z2-9]{6}$')
);

create table if not exists public.friendships (
  id         uuid primary key default gen_random_uuid(),
  user_a     uuid not null references auth.users (id) on delete cascade,
  user_b     uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  check (user_a < user_b),
  unique (user_a, user_b)
);

alter table public.profiles enable row level security;
alter table public.friend_codes enable row level security;
alter table public.friendships enable row level security;
revoke all on public.profiles, public.friend_codes, public.friendships from anon, authenticated;
-- All access goes through the functions below.

create or replace function public.new_friend_code()
returns text language plpgsql security definer set search_path = public as $$
declare
  alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v text;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  loop
    v := '';
    for i in 1..6 loop
      v := v || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    begin
      insert into friend_codes (user_id, code) values (auth.uid(), v)
      on conflict (user_id) do update set code = excluded.code;
      return v;
    exception when unique_violation then
      -- code taken by someone else, try again
    end;
  end loop;
end;
$$;

create or replace function public.my_friend_code()
returns text language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select code into v from friend_codes where user_id = auth.uid();
  return coalesce(v, public.new_friend_code());
end;
$$;

create or replace function public.add_friend(p_code text)
returns text language plpgsql security definer set search_path = public as $$
declare
  other uuid;
  n int;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select user_id into other from friend_codes where code = upper(btrim(p_code));
  if other is null then raise exception 'code_not_found'; end if;
  if other = auth.uid() then raise exception 'own_code'; end if;
  select count(*) into n from friendships where user_a = auth.uid() or user_b = auth.uid();
  if n >= 100 then raise exception 'too_many_friends'; end if;
  insert into friendships (user_a, user_b)
  values (least(auth.uid(), other), greatest(auth.uid(), other))
  on conflict do nothing;
  return 'ok';
end;
$$;

create or replace function public.list_friends()
returns table (friendship_id uuid, handle text, home_city text, since timestamptz)
language sql stable security definer set search_path = public as $$
  select f.id,
         coalesce(h.handle, 'New friend'),
         coalesce(p.home_city, 'other'),
         f.created_at
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  left join chat_handles h on h.user_id = o.other
  left join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
  order by f.created_at desc;
$$;

create or replace function public.remove_friend(p_friendship uuid)
returns void language sql security definer set search_path = public as $$
  delete from friendships where id = p_friendship and auth.uid() in (user_a, user_b);
$$;

create or replace function public.set_home_city(p_city text)
returns void language sql security definer set search_path = public as $$
  insert into profiles (user_id, home_city) values (auth.uid(), p_city)
  on conflict (user_id) do update set home_city = excluded.home_city;
$$;

create or replace function public.my_home_city()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select home_city from profiles where user_id = auth.uid()), 'other');
$$;

do $$
declare f text;
begin
  foreach f in array array['new_friend_code()', 'my_friend_code()', 'add_friend(text)', 'list_friends()',
                           'remove_friend(uuid)', 'set_home_city(text)', 'my_home_city()']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ════════ 007_live_location ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 007 · live location for friends
-- Run after 006_friends.sql.
--
-- Safety design (users are teenagers):
--   • OFF by default. Each person chooses: off / approximate (~1 km) / precise.
--   • Only people who are already friends (added each other via code or
--     invite link) can see it. Nobody else, ever.
--   • Only the LATEST position is stored (one row per user, overwritten).
--     No history, no trails.
--   • Positions older than 15 minutes are not shown ("last seen" instead),
--     and turning sharing off deletes the stored position immediately.
--   • Updates only while the app is open on the phone.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.friend_locations (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  mode       text not null check (mode in ('approx', 'precise')),
  latitude   double precision not null check (latitude between -90 and 90),
  longitude  double precision not null check (longitude between -180 and 180),
  updated_at timestamptz not null default now()
);

alter table public.profiles
  add column if not exists location_mode text not null default 'off'
    check (location_mode in ('off', 'approx', 'precise'));

alter table public.friend_locations enable row level security;
revoke all on public.friend_locations from anon, authenticated;

create or replace function public.set_location_mode(p_mode text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if p_mode not in ('off', 'approx', 'precise') then raise exception 'bad_mode'; end if;
  insert into profiles (user_id, location_mode) values (auth.uid(), p_mode)
  on conflict (user_id) do update set location_mode = excluded.location_mode;
  if p_mode = 'off' then
    delete from friend_locations where user_id = auth.uid();
  end if;
end;
$$;

create or replace function public.my_location_mode()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select location_mode from profiles where user_id = auth.uid()), 'off');
$$;

create or replace function public.update_my_location(p_lat double precision, p_lng double precision)
returns void language plpgsql security definer set search_path = public as $$
declare m text;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select location_mode into m from profiles where user_id = auth.uid();
  if coalesce(m, 'off') = 'off' then return; end if;
  -- approximate: round to 2 decimals (~1 km) on the SERVER, so precise
  -- coordinates are never stored for people who chose "approximate".
  if m = 'approx' then
    p_lat := round(p_lat::numeric, 2);
    p_lng := round(p_lng::numeric, 2);
  end if;
  insert into friend_locations (user_id, mode, latitude, longitude, updated_at)
  values (auth.uid(), m, p_lat, p_lng, now())
  on conflict (user_id) do update
    set mode = excluded.mode, latitude = excluded.latitude,
        longitude = excluded.longitude, updated_at = now();
end;
$$;

-- Friends' latest positions (only mutual friends, only the last 15 minutes).
create or replace function public.friends_locations()
returns table (friendship_id uuid, handle text, mode text, latitude double precision,
               longitude double precision, updated_at timestamptz)
language sql stable security definer set search_path = public as $$
  select f.id, coalesce(h.handle, 'Friend'), l.mode, l.latitude, l.longitude, l.updated_at
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join friend_locations l on l.user_id = o.other
  left join chat_handles h on h.user_id = o.other
  join profiles p on p.user_id = o.other and p.location_mode <> 'off'
  where auth.uid() in (f.user_a, f.user_b)
    and l.updated_at > now() - interval '15 minutes';
$$;

do $$
declare f text;
begin
  foreach f in array array['set_location_mode(text)', 'my_location_mode()',
                           'update_my_location(double precision, double precision)', 'friends_locations()']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- Optional clean-up: delete positions older than a day (run daily with pg_cron):
-- delete from public.friend_locations where updated_at < now() - interval '1 day';

-- ════════ 008_global ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 008 · stories anywhere in the world
-- Run after 007_live_location.sql.
--   • A story can be shared in any city, not only Dushanbe / the US city.
--   • Each story keeps a short human place name ("Rudaki Park, Dushanbe").
-- The Dushanbe ⇄ USA comparison dashboard keeps working: it simply filters
-- city = 'dushanbe' / 'us_city'.
-- ════════════════════════════════════════════════════════════════════

alter table public.map_pins drop constraint if exists map_pins_city_check;
alter table public.map_pins
  add constraint map_pins_city_check check (city ~ '^[a-z_]{2,40}$');

alter table public.map_pins
  add column if not exists place_name text check (place_name is null or char_length(place_name) <= 80);

grant select (place_name) on public.map_pins to anon, authenticated;
grant insert (place_name) on public.map_pins to authenticated;

create index if not exists map_pins_geo_idx on public.map_pins (latitude, longitude) where is_approved;

-- ════════ 009_avatars_media ════════
-- 009: avatars, photo/video stories, and richer friend locations.

-- Avatars: a short code like "s2h3c1e0m1a1b4t2" (see lib/avatar.ts). Null = anonymous story.
alter table public.map_pins add column if not exists avatar text
  check (avatar is null or avatar ~ '^([shcemabt]\d){8}$');
alter table public.profiles add column if not exists avatar text
  check (avatar is null or avatar ~ '^([shcemabt]\d){8}$');

-- Photo / video attached to a story. Only files in our own bucket are accepted.
alter table public.map_pins add column if not exists media_url text;
alter table public.map_pins add column if not exists media_type text check (media_type in ('image', 'video'));
alter table public.map_pins drop constraint if exists map_pins_media_url_check;
alter table public.map_pins add constraint map_pins_media_url_check
  check (media_url is null or media_url ~ '^https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/story-media/[0-9a-f-]{36}\.(jpg|mp4|mov|webm)$');

grant select (avatar, media_url, media_type) on public.map_pins to anon, authenticated;
grant insert (avatar, media_url, media_type) on public.map_pins to authenticated;

-- Storage bucket: signed-in users can upload; files are random UUID names.
-- Stories stay hidden on the map until a moderator approves them (is_approved);
-- moderators should also delete media of rejected stories.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('story-media', 'story-media', true, 26214400,
        array['image/jpeg', 'video/mp4', 'video/quicktime', 'video/webm'])
on conflict (id) do nothing;

drop policy if exists "story media upload" on storage.objects;
create policy "story media upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'story-media');

-- Friend locations: when the friend arrived at the current spot, and how many approved stories they shared.
alter table public.friend_locations add column if not exists arrived_at timestamptz default now();

drop function if exists public.friends_locations();
create function public.friends_locations()
returns table (friendship_id uuid, handle text, mode text, latitude double precision,
               longitude double precision, updated_at timestamptz, arrived_at timestamptz, story_count int)
language sql stable security definer set search_path = public as $$
  select f.id, coalesce(h.handle, 'Friend'), l.mode, l.latitude, l.longitude, l.updated_at, l.arrived_at,
         (select count(*)::int from map_pins m where m.user_id = o.other and m.is_approved)
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join friend_locations l on l.user_id = o.other
  left join chat_handles h on h.user_id = o.other
  join profiles p on p.user_id = o.other and p.location_mode <> 'off'
  where auth.uid() in (f.user_a, f.user_b)
    and l.updated_at > now() - interval '15 minutes';
$$;
revoke all on function public.friends_locations() from public;
grant execute on function public.friends_locations() to authenticated;

-- Reset arrived_at only when the person moves more than ~150 m.
create or replace function public.keep_arrived_at() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and abs(new.latitude - old.latitude) < 0.0014 and abs(new.longitude - old.longitude) < 0.0018 then
    new.arrived_at := old.arrived_at;
  else
    new.arrived_at := now();
  end if;
  return new;
end $$;
drop trigger if exists friend_locations_arrived on public.friend_locations;
create trigger friend_locations_arrived before insert or update on public.friend_locations
  for each row execute function public.keep_arrived_at();

-- ════════ 010_social ════════
-- 010: friend chat, nudges, profile photos, friend requests & suggestions,
-- mutual friends, friends-only stories and place ratings.
-- Run after 001–009.

-- helper: the two people of a friendship you belong to
create or replace function public.is_my_friendship(p_friendship uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from friendships f where f.id = p_friendship and auth.uid() in (f.user_a, f.user_b));
$$;

create or replace function public.my_friend_ids()
returns setof uuid language sql stable security definer set search_path = public as $$
  select case when f.user_a = auth.uid() then f.user_b else f.user_a end
  from friendships f where auth.uid() in (f.user_a, f.user_b);
$$;

-- ── 1. Private chat between friends (nudges are short messages: 👋 / 📳) ──
create table if not exists public.direct_messages (
  id            uuid primary key default gen_random_uuid(),
  friendship_id uuid not null references public.friendships (id) on delete cascade,
  sender        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  body          text not null check (char_length(body) between 1 and 500),
  created_at    timestamptz not null default now()
);
create index if not exists direct_messages_thread on public.direct_messages (friendship_id, created_at);
alter table public.direct_messages enable row level security;
revoke all on public.direct_messages from anon, authenticated;
grant select, insert on public.direct_messages to authenticated;

drop policy if exists dm_read on public.direct_messages;
create policy dm_read on public.direct_messages for select to authenticated
  using (public.is_my_friendship(friendship_id));
drop policy if exists dm_write on public.direct_messages;
create policy dm_write on public.direct_messages for insert to authenticated
  with check (sender = auth.uid() and public.is_my_friendship(friendship_id)
              -- no phone numbers, e-mails or links in teen chats
              and body !~* '(\+?\d[\d\s().-]{7,}\d)|([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})|(https?://|www\.)'
              -- at most 30 messages a minute per person
              and (select count(*) from direct_messages d where d.sender = auth.uid() and d.created_at > now() - interval '1 minute') < 30);
do $$ begin if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'direct_messages') then alter publication supabase_realtime add table public.direct_messages; end if; end $$;

-- ── 2. Profile: cartoon avatar (public), photo (friends only), discoverable ──
alter table public.profiles add column if not exists photo_url text
  check (photo_url is null or photo_url ~ '^https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/avatars/[0-9a-f-]{36}\.jpg$');
alter table public.profiles add column if not exists discoverable boolean not null default true;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 1048576, array['image/jpeg'])
on conflict (id) do nothing;
drop policy if exists "avatar upload" on storage.objects;
create policy "avatar upload" on storage.objects for insert to authenticated with check (bucket_id = 'avatars');

create or replace function public.set_my_profile(p_avatar text, p_photo text, p_discoverable boolean)
returns void language sql security definer set search_path = public as $$
  insert into profiles (user_id, avatar, photo_url, discoverable) values (auth.uid(), p_avatar, p_photo, p_discoverable)
  on conflict (user_id) do update set avatar = excluded.avatar, photo_url = excluded.photo_url, discoverable = excluded.discoverable;
$$;

-- friends list now includes avatar, photo and mutual friends
drop function if exists public.list_friends();
create function public.list_friends()
returns table (friendship_id uuid, handle text, home_city text, since timestamptz, avatar text, photo_url text, mutual text[])
language sql stable security definer set search_path = public as $$
  select f.id, coalesce(h.handle, 'New friend'), coalesce(p.home_city, 'other'), f.created_at, p.avatar, p.photo_url,
         coalesce((select array_agg(coalesce(mh.handle, 'Friend'))
                   from my_friend_ids() m
                   join friendships f2 on (f2.user_a = m and f2.user_b = o.other) or (f2.user_b = m and f2.user_a = o.other)
                   left join chat_handles mh on mh.user_id = m), '{}')
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  left join chat_handles h on h.user_id = o.other
  left join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
  order by f.created_at desc;
$$;

-- ── 3. Friend requests & suggestions (friends of friends only) ──
create table if not exists public.friend_requests (
  id         uuid primary key default gen_random_uuid(),
  from_user  uuid not null default auth.uid() references auth.users (id) on delete cascade,
  to_user    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (from_user, to_user)
);
alter table public.friend_requests enable row level security;
revoke all on public.friend_requests from anon, authenticated;

create or replace function public.mutual_handles(p_other uuid)
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(coalesce(h.handle, 'Friend')), '{}')
  from my_friend_ids() m
  join friendships f on (f.user_a = m and f.user_b = p_other) or (f.user_b = m and f.user_a = p_other)
  left join chat_handles h on h.user_id = m;
$$;

create or replace function public.friend_suggestions()
returns table (user_ref uuid, handle text, avatar text, home_city text, mutual text[])
language sql stable security definer set search_path = public as $$
  with fof as (
    select distinct case when f.user_a = m then f.user_b else f.user_a end as other
    from my_friend_ids() m join friendships f on m in (f.user_a, f.user_b)
  )
  select x.other, coalesce(h.handle, 'Someone'), p.avatar, coalesce(p.home_city, 'other'), mutual_handles(x.other)
  from fof x
  left join chat_handles h on h.user_id = x.other
  left join profiles p on p.user_id = x.other
  where x.other <> auth.uid()
    and x.other not in (select my_friend_ids())
    and coalesce(p.discoverable, true)
    and not exists (select 1 from friend_requests r where r.from_user = auth.uid() and r.to_user = x.other)
  order by cardinality(mutual_handles(x.other)) desc
  limit 20;
$$;

create or replace function public.send_friend_request(p_user_ref uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  -- only someone you share a friend with, who allows suggestions
  if cardinality(mutual_handles(p_user_ref)) = 0 then raise exception 'not_suggested'; end if;
  if (select count(*) from friend_requests where from_user = auth.uid() and created_at > now() - interval '1 day') >= 20 then
    raise exception 'rate_limited';
  end if;
  insert into friend_requests (from_user, to_user) values (auth.uid(), p_user_ref) on conflict do nothing;
end $$;

create or replace function public.incoming_friend_requests()
returns table (request_id uuid, handle text, avatar text, home_city text, mutual text[], created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, coalesce(h.handle, 'Someone'), p.avatar, coalesce(p.home_city, 'other'), mutual_handles(r.from_user), r.created_at
  from friend_requests r
  left join chat_handles h on h.user_id = r.from_user
  left join profiles p on p.user_id = r.from_user
  where r.to_user = auth.uid()
  order by r.created_at desc;
$$;

create or replace function public.answer_friend_request(p_request uuid, p_accept boolean)
returns void language plpgsql security definer set search_path = public as $$
declare r friend_requests;
begin
  select * into r from friend_requests where id = p_request and to_user = auth.uid();
  if not found then return; end if;
  if p_accept then
    insert into friendships (user_a, user_b)
    values (least(r.from_user, r.to_user), greatest(r.from_user, r.to_user)) on conflict do nothing;
  end if;
  delete from friend_requests where id = p_request;
end $$;

-- ── 4. Stories from friends only (friends see who posted) ──
create or replace function public.friends_pins()
returns table (id uuid, latitude double precision, longitude double precision, city text, emotion text, story text,
               language text, created_at timestamptz, place_name text, avatar text, media_url text, media_type text, friend_handle text)
language sql stable security definer set search_path = public as $$
  select m.id, m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name,
         m.avatar, m.media_url, m.media_type, coalesce(h.handle, 'Friend')
  from map_pins m
  left join chat_handles h on h.user_id = m.user_id
  where m.is_approved and m.user_id in (select my_friend_ids())
    and m.avatar is not null            -- stories posted anonymously stay anonymous, even to friends
  order by m.created_at desc
  limit 300;
$$;

-- ── 5. Place ratings (1–5 stars per ~100 m spot, one vote per person) ──
create table if not exists public.place_ratings (
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  place_key  text not null check (place_key ~ '^-?\d{1,2}\.\d{3},-?\d{1,3}\.\d{3}$'),
  place_name text check (char_length(place_name) <= 80),
  stars      smallint not null check (stars between 1 and 5),
  updated_at timestamptz not null default now(),
  primary key (user_id, place_key)
);
alter table public.place_ratings enable row level security;
revoke all on public.place_ratings from anon, authenticated;

create or replace function public.rate_place(p_key text, p_name text, p_stars int)
returns void language sql security definer set search_path = public as $$
  insert into place_ratings (user_id, place_key, place_name, stars) values (auth.uid(), p_key, left(p_name, 80), p_stars)
  on conflict (user_id, place_key) do update set stars = excluded.stars, place_name = excluded.place_name, updated_at = now();
$$;

create or replace function public.place_rating(p_key text)
returns table (avg numeric, count int, mine int)
language sql stable security definer set search_path = public as $$
  select round(avg(stars)::numeric, 2), count(*)::int,
         (select stars from place_ratings where place_key = p_key and user_id = auth.uid())::int
  from place_ratings where place_key = p_key;
$$;

do $$
declare f text;
begin
  foreach f in array array['is_my_friendship(uuid)', 'my_friend_ids()', 'set_my_profile(text, text, boolean)', 'list_friends()',
                           'mutual_handles(uuid)', 'friend_suggestions()', 'send_friend_request(uuid)', 'incoming_friend_requests()',
                           'answer_friend_request(uuid, boolean)', 'friends_pins()', 'rate_place(text, text, int)', 'place_rating(text)']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ════════ 011_accounts ════════
-- 011: usernames, public / private accounts, people search, profiles.
--
--   • Every account can pick a unique @username (3–20: a-z 0-9 . _).
--   • Accounts are PRIVATE by default (teen safety). Private: others see only
--     nickname, cartoon avatar, city and mutual friends. Public: anyone signed
--     in can also see story count, friend count and stories posted with avatar.
--   • Stories posted anonymously are never linked to a profile, even for friends.
--   • Anyone can be found by exact-ish @username search and sent a request;
--     a request does nothing until the other person accepts it.

alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists is_private boolean not null default true;
alter table public.profiles drop constraint if exists profiles_username_format;
alter table public.profiles add constraint profiles_username_format
  check (username is null or (username ~ '^[a-z0-9._]{3,20}$' and username !~ '^\.' and username !~ '\.$' and username !~ '\.\.'));
create unique index if not exists profiles_username_key on public.profiles (lower(username));

-- names nobody may take
create or replace function public.username_reserved(p text)
returns boolean language sql immutable as $$
  select p in ('admin', 'administrator', 'support', 'help', 'rendezvous', 'rendez.vous', 'official', 'moderator', 'mod', 'system', 'root', 'flex', 'staff');
$$;

create or replace function public.get_my_account()
returns table (username text, is_private boolean)
language sql stable security definer set search_path = public as $$
  select p.username, coalesce(p.is_private, true) from profiles p where p.user_id = auth.uid()
  union all
  select null, true where not exists (select 1 from profiles where user_id = auth.uid())
  limit 1;
$$;

create or replace function public.set_username(p_username text)
returns void language plpgsql security definer set search_path = public as $$
declare u text := lower(trim(p_username));
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if u !~ '^[a-z0-9._]{3,20}$' or u ~ '^\.' or u ~ '\.$' or u ~ '\.\.' or username_reserved(u) then
    raise exception 'username_invalid';
  end if;
  if exists (select 1 from profiles where lower(username) = u and user_id <> auth.uid()) then
    raise exception 'username_taken';
  end if;
  insert into profiles (user_id, username) values (auth.uid(), u)
  on conflict (user_id) do update set username = excluded.username;
end $$;

create or replace function public.set_privacy(p_private boolean)
returns void language sql security definer set search_path = public as $$
  insert into profiles (user_id, is_private) values (auth.uid(), p_private)
  on conflict (user_id) do update set is_private = excluded.is_private;
$$;

-- Search by username (or nickname). Needs 2+ characters, returns at most 15.
create or replace function public.search_users(p_query text)
returns table (user_ref uuid, handle text, username text, avatar text, home_city text, is_private boolean, mutual text[])
language sql stable security definer set search_path = public as $$
  with q as (select lower(regexp_replace(coalesce(p_query, ''), '[^a-zA-Z0-9._]', '', 'g')) as s)
  select p.user_id, coalesce(h.handle, '@' || p.username, 'Someone'), p.username, p.avatar, p.home_city, p.is_private, mutual_handles(p.user_id)
  from profiles p, q
  left join lateral (select handle from chat_handles where user_id = p.user_id) h on true
  where length(q.s) >= 2
    and auth.uid() is not null
    and p.user_id <> auth.uid()
    and p.username is not null
    and (p.username like q.s || '%' or (length(q.s) >= 3 and p.username like '%' || q.s || '%'))
  order by (p.username = q.s) desc, length(p.username), p.username
  limit 15;
$$;

-- What you may see about one person.
create or replace function public.get_profile(p_user_ref uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare
  p profiles;
  friend boolean;
  can_see boolean;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select * into p from profiles where user_id = p_user_ref;
  friend := p_user_ref in (select my_friend_ids());
  can_see := friend or not coalesce(p.is_private, true);
  return json_build_object(
    'handle', coalesce((select handle from chat_handles where user_id = p_user_ref), '@' || p.username, 'Someone'),
    'username', p.username,
    'avatar', p.avatar,
    'home_city', coalesce(p.home_city, 'other'),
    'is_private', coalesce(p.is_private, true),
    'is_friend', friend,
    'requested', exists (select 1 from friend_requests where from_user = auth.uid() and to_user = p_user_ref),
    'story_count', (select count(*) from map_pins where user_id = p_user_ref and is_approved),
    'friend_count', case when can_see then (select count(*) from friendships where p_user_ref in (user_a, user_b)) end,
    'mutual', mutual_handles(p_user_ref),
    'stories', case when can_see then coalesce((
      select json_agg(s order by s.created_at desc) from (
        select id, latitude, longitude, city, emotion, story, language, created_at, place_name, avatar, media_url, media_type
        from map_pins
        where user_id = p_user_ref and is_approved and avatar is not null   -- anonymous stories stay anonymous
        order by created_at desc limit 12
      ) s), '[]'::json) end
  );
end $$;

-- Requests: allowed to anyone you can find (suggested or searched), still need acceptance.
create or replace function public.send_friend_request(p_user_ref uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_user_ref = auth.uid() then raise exception 'invalid'; end if;
  if p_user_ref in (select my_friend_ids()) then return; end if;
  if (select count(*) from friend_requests where from_user = auth.uid() and created_at > now() - interval '1 day') >= 30 then
    raise exception 'rate_limited';
  end if;
  -- if they already asked you, this simply makes you friends
  if exists (select 1 from friend_requests where from_user = p_user_ref and to_user = auth.uid()) then
    insert into friendships (user_a, user_b) values (least(auth.uid(), p_user_ref), greatest(auth.uid(), p_user_ref)) on conflict do nothing;
    delete from friend_requests where from_user = p_user_ref and to_user = auth.uid();
    return;
  end if;
  insert into friend_requests (from_user, to_user) values (auth.uid(), p_user_ref) on conflict do nothing;
end $$;

-- suggestions now carry the username too
drop function if exists public.friend_suggestions();
create function public.friend_suggestions()
returns table (user_ref uuid, handle text, avatar text, home_city text, mutual text[], username text)
language sql stable security definer set search_path = public as $$
  with fof as (
    select distinct case when f.user_a = m then f.user_b else f.user_a end as other
    from my_friend_ids() m join friendships f on m in (f.user_a, f.user_b)
  )
  select x.other, coalesce(h.handle, 'Someone'), p.avatar, coalesce(p.home_city, 'other'), mutual_handles(x.other), p.username
  from fof x
  left join chat_handles h on h.user_id = x.other
  left join profiles p on p.user_id = x.other
  where x.other <> auth.uid()
    and x.other not in (select my_friend_ids())
    and coalesce(p.discoverable, true)
    and not exists (select 1 from friend_requests r where r.from_user = auth.uid() and r.to_user = x.other)
  order by cardinality(mutual_handles(x.other)) desc
  limit 20;
$$;


-- friends list now carries the username too
drop function if exists public.list_friends();
create function public.list_friends()
returns table (friendship_id uuid, handle text, home_city text, since timestamptz, avatar text, photo_url text, mutual text[], username text)
language sql stable security definer set search_path = public as $$
  select f.id, coalesce(h.handle, '@' || p.username, 'New friend'), coalesce(p.home_city, 'other'), f.created_at, p.avatar, p.photo_url,
         mutual_handles(o.other), p.username
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  left join chat_handles h on h.user_id = o.other
  left join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
  order by f.created_at desc;
$$;

do $$
declare f text;
begin
  foreach f in array array['get_my_account()', 'set_username(text)', 'set_privacy(boolean)', 'search_users(text)',
                           'get_profile(uuid)', 'send_friend_request(uuid)', 'friend_suggestions()', 'list_friends()']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ════════ 012_appstore ════════
-- 012: what the App Store requires from apps with user content and accounts.
--   • Report stories and people (Guideline 1.2) — moderators act within 24 hours.
--   • Block people (1.2) — ends friendship, chats, requests, suggestions both ways.
--   • Delete your account inside the app (5.1.1(v)) — removes everything you posted.

-- ── reports ───────────────────────────────────────────────────────────
create table if not exists public.content_reports (
  id          uuid primary key default gen_random_uuid(),
  reporter    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  kind        text not null check (kind in ('story', 'user', 'friendship')),
  target      text not null check (char_length(target) <= 64),
  target_user uuid references auth.users (id) on delete cascade,  -- who is being reported (filled in for moderators)
  reason      text not null check (reason in ('bullying', 'personal', 'sexual', 'violence', 'selfharm', 'spam', 'other')),
  status      text not null default 'open' check (status in ('open', 'resolved', 'dismissed')),
  created_at  timestamptz not null default now(),
  unique (reporter, kind, target)
);
create index if not exists content_reports_open on public.content_reports (status, created_at);
alter table public.content_reports enable row level security;
revoke all on public.content_reports from anon, authenticated;

create or replace function public.report_content(p_kind text, p_target text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare who uuid;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if (select count(*) from content_reports where reporter = auth.uid() and created_at > now() - interval '1 day') >= 50 then
    raise exception 'rate_limited';
  end if;
  if p_kind = 'story' then
    select user_id into who from map_pins where id::text = p_target;
    -- a story reported by 3 different people is hidden until a moderator looks at it
    if (select count(distinct reporter) from content_reports where kind = 'story' and target = p_target and status = 'open') >= 2 then
      update map_pins set is_approved = false where id::text = p_target;
    end if;
  elsif p_kind = 'user' then
    who := p_target::uuid;
  elsif p_kind = 'friendship' then
    select case when f.user_a = auth.uid() then f.user_b else f.user_a end into who
    from friendships f where f.id::text = p_target and auth.uid() in (f.user_a, f.user_b);
  else
    raise exception 'invalid';
  end if;
  insert into content_reports (reporter, kind, target, target_user, reason)
  values (auth.uid(), p_kind, p_target, who, p_reason)
  on conflict (reporter, kind, target) do update set reason = excluded.reason, created_at = now(), status = 'open';
end $$;

-- ── blocks ────────────────────────────────────────────────────────────
create table if not exists public.blocks (
  blocker    uuid not null references auth.users (id) on delete cascade,
  blocked    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table public.blocks enable row level security;
revoke all on public.blocks from anon, authenticated;

create or replace function public.is_blocked_between(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from blocks where (blocker = a and blocked = b) or (blocker = b and blocked = a));
$$;

create or replace function public.block_user(p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_user = auth.uid() then raise exception 'invalid'; end if;
  insert into blocks (blocker, blocked) values (auth.uid(), p_user) on conflict do nothing;
  delete from friendships where (user_a = auth.uid() and user_b = p_user) or (user_a = p_user and user_b = auth.uid());
  delete from friend_requests where (from_user = auth.uid() and to_user = p_user) or (from_user = p_user and to_user = auth.uid());
end $$;

create or replace function public.block_friendship(p_friendship uuid)
returns void language plpgsql security definer set search_path = public as $$
declare other uuid;
begin
  select case when f.user_a = auth.uid() then f.user_b else f.user_a end into other
  from friendships f where f.id = p_friendship and auth.uid() in (f.user_a, f.user_b);
  if other is null then raise exception 'not_found'; end if;
  perform block_user(other);
end $$;

create or replace function public.unblock_user(p_user uuid)
returns void language sql security definer set search_path = public as $$
  delete from blocks where blocker = auth.uid() and blocked = p_user;
$$;

create or replace function public.list_blocked()
returns table (user_ref uuid, handle text)
language sql stable security definer set search_path = public as $$
  select b.blocked, coalesce(h.handle, '@' || p.username, 'Someone')
  from blocks b
  left join chat_handles h on h.user_id = b.blocked
  left join profiles p on p.user_id = b.blocked
  where b.blocker = auth.uid()
  order by b.created_at desc;
$$;

-- Blocked people can't send requests, can't be found, aren't suggested.
create or replace function public.send_friend_request(p_user_ref uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_user_ref = auth.uid() then raise exception 'invalid'; end if;
  if is_blocked_between(auth.uid(), p_user_ref) then raise exception 'not_allowed'; end if;
  if p_user_ref in (select my_friend_ids()) then return; end if;
  if (select count(*) from friend_requests where from_user = auth.uid() and created_at > now() - interval '1 day') >= 30 then
    raise exception 'rate_limited';
  end if;
  if exists (select 1 from friend_requests where from_user = p_user_ref and to_user = auth.uid()) then
    insert into friendships (user_a, user_b) values (least(auth.uid(), p_user_ref), greatest(auth.uid(), p_user_ref)) on conflict do nothing;
    delete from friend_requests where from_user = p_user_ref and to_user = auth.uid();
    return;
  end if;
  insert into friend_requests (from_user, to_user) values (auth.uid(), p_user_ref) on conflict do nothing;
end $$;

create or replace function public.search_users(p_query text)
returns table (user_ref uuid, handle text, username text, avatar text, home_city text, is_private boolean, mutual text[])
language sql stable security definer set search_path = public as $$
  with q as (select lower(regexp_replace(coalesce(p_query, ''), '[^a-zA-Z0-9._]', '', 'g')) as s)
  select p.user_id, coalesce(h.handle, '@' || p.username, 'Someone'), p.username, p.avatar, p.home_city, p.is_private, mutual_handles(p.user_id)
  from profiles p, q
  left join lateral (select handle from chat_handles where user_id = p.user_id) h on true
  where length(q.s) >= 2
    and auth.uid() is not null
    and p.user_id <> auth.uid()
    and p.username is not null
    and not is_blocked_between(auth.uid(), p.user_id)
    and (p.username like q.s || '%' or (length(q.s) >= 3 and p.username like '%' || q.s || '%'))
  order by (p.username = q.s) desc, length(p.username), p.username
  limit 15;
$$;

drop function if exists public.friend_suggestions();
create function public.friend_suggestions()
returns table (user_ref uuid, handle text, avatar text, home_city text, mutual text[], username text)
language sql stable security definer set search_path = public as $$
  with fof as (
    select distinct case when f.user_a = m then f.user_b else f.user_a end as other
    from my_friend_ids() m join friendships f on m in (f.user_a, f.user_b)
  )
  select x.other, coalesce(h.handle, '@' || p.username, 'Someone'), p.avatar, coalesce(p.home_city, 'other'), mutual_handles(x.other), p.username
  from fof x
  left join chat_handles h on h.user_id = x.other
  left join profiles p on p.user_id = x.other
  where x.other <> auth.uid()
    and x.other not in (select my_friend_ids())
    and coalesce(p.discoverable, true)
    and not is_blocked_between(auth.uid(), x.other)
    and not exists (select 1 from friend_requests r where r.from_user = auth.uid() and r.to_user = x.other)
  order by cardinality(mutual_handles(x.other)) desc
  limit 20;
$$;

-- ── delete my account ─────────────────────────────────────────────────
-- Removing the auth user cascades to: profile, stories, chats, friendships, requests,
-- live location, ratings, reports and blocks (all reference auth.users on delete cascade).
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not_signed_in'; end if;
  delete from auth.users where id = me;
end $$;

do $$
declare f text;
begin
  foreach f in array array['report_content(text, text, text)', 'is_blocked_between(uuid, uuid)', 'block_user(uuid)', 'block_friendship(uuid)',
                           'unblock_user(uuid)', 'list_blocked()', 'send_friend_request(uuid)', 'search_users(text)',
                           'friend_suggestions()', 'delete_my_account()']
  loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ════════ 013_calls ════════
-- 013: private voice-call channels.
-- The app signals calls over Supabase Realtime on a PRIVATE channel named "call:<friendship id>".
-- These rules let only the two friends of that friendship send or receive on it.
do $$
begin
  if to_regclass('realtime.messages') is null then
    raise notice 'realtime.messages not found (not a Supabase database) — skipping call channel rules';
    return;
  end if;
  execute 'drop policy if exists "friends can listen to call channel" on realtime.messages';
  execute 'drop policy if exists "friends can send on call channel" on realtime.messages';
  execute $p$
    create policy "friends can listen to call channel" on realtime.messages for select to authenticated
    using (case when realtime.topic() ~ '^call:[0-9a-f-]{36}$'
                then public.is_my_friendship(substring(realtime.topic() from 6)::uuid) else false end)
  $p$;
  execute $p$
    create policy "friends can send on call channel" on realtime.messages for insert to authenticated
    with check (case when realtime.topic() ~ '^call:[0-9a-f-]{36}$'
                     then public.is_my_friendship(substring(realtime.topic() from 6)::uuid) else false end)
  $p$;
end $$;

-- ════════ 014_admin ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 014 · admin panel, live settings, security hardening
-- Safe to run more than once.
--
--   • admins: who may open the admin panel. Only SQL (the owner) can add rows.
--   • app_settings: values the app reads live (banner, maintenance, features,
--     story rules, blocked words). Everyone can read them; only admins change them.
--   • admin_* functions: every one checks is_admin() first and writes to admin_log.
--   • Stories: auto-approval (off / text only / all) with a server-side filter;
--     the daily limit comes from settings.
--   • Bans: banned accounts can't sign in, post, upload or message.
--   • Hardening: nothing is readable by signed-out visitors except settings;
--     no function runs for signed-out visitors; uploads must use random names
--     and are rate limited; every function has a fixed search_path.
-- ════════════════════════════════════════════════════════════════════

-- ── admins ────────────────────────────────────────────────────────────
create table if not exists public.admins (
  user_id  uuid primary key references auth.users (id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from admins where user_id = auth.uid());
$$;

create or replace function public.assert_admin()
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
end $$;

-- ── audit log ─────────────────────────────────────────────────────────
create table if not exists public.admin_log (
  id         bigint generated always as identity primary key,
  admin_id   uuid references auth.users (id) on delete set null,
  action     text not null,
  target     text,
  details    jsonb,
  created_at timestamptz not null default now()
);
create index if not exists admin_log_recent on public.admin_log (created_at desc);
alter table public.admin_log enable row level security;
revoke all on public.admin_log from anon, authenticated;

create or replace function public.admin_note(p_action text, p_target text, p_details jsonb default null)
returns void language sql security definer set search_path = public as $$
  insert into admin_log (admin_id, action, target, details) values (auth.uid(), p_action, p_target, p_details);
$$;

-- ── live settings ─────────────────────────────────────────────────────
create table if not exists public.app_settings (
  key        text primary key check (key in ('announcement', 'maintenance', 'features', 'stories', 'support_email', 'refresh', 'blocked_words')),
  value      jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users (id) on delete set null
);
alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated;
grant select (key, value, updated_at) on public.app_settings to anon, authenticated;
drop policy if exists "settings are public" on public.app_settings;
create policy "settings are public" on public.app_settings for select to anon, authenticated using (true);

insert into public.app_settings (key, value) values
  ('announcement',  '{"on": false, "en": "", "ru": "", "tone": "info", "link": ""}'),
  ('maintenance',   '{"on": false, "en": "", "ru": ""}'),
  ('features',      '{"stories": true, "media": true, "chat": true, "calls": true, "live_location": true, "friend_requests": true}'),
  ('stories',       '{"auto_approve": "text", "daily_limit": 3}'),
  ('support_email', '""'),
  ('refresh',       '{"at": 0}'),
  ('blocked_words', '[]')
on conflict (key) do nothing;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'app_settings') then
    alter publication supabase_realtime add table public.app_settings;
  end if;
exception when undefined_object then null;  -- no realtime publication (local test databases)
end $$;

create or replace function public.app_setting(p_key text)
returns jsonb language sql stable security definer set search_path = public as $$
  select value from app_settings where key = p_key;
$$;

create or replace function public.feature_on(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((app_setting('features') ->> p_name)::boolean, true);
$$;

create or replace function public.admin_set_setting(p_key text, p_value jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform assert_admin();
  if p_value is null or pg_column_size(p_value) > 16000 then raise exception 'invalid'; end if;
  if p_key in ('announcement', 'maintenance', 'features', 'stories', 'refresh') and jsonb_typeof(p_value) <> 'object' then raise exception 'invalid'; end if;
  if p_key = 'blocked_words' and (jsonb_typeof(p_value) <> 'array' or jsonb_array_length(p_value) > 500) then raise exception 'invalid'; end if;
  if p_key = 'support_email' and (jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}' <> '' and p_value #>> '{}' !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$')) then
    raise exception 'invalid';
  end if;
  if p_key = 'stories' and (
       coalesce(p_value ->> 'auto_approve', '') not in ('off', 'text', 'all')
       or coalesce(p_value ->> 'daily_limit', '') !~ '^\d{1,2}$'
       or (p_value ->> 'daily_limit')::int not between 1 and 50) then
    raise exception 'invalid';
  end if;
  insert into app_settings (key, value, updated_at, updated_by) values (p_key, p_value, now(), auth.uid())
  on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = auth.uid();
  perform admin_note('setting', p_key, p_value);
end $$;

-- ── bans ──────────────────────────────────────────────────────────────
-- Only answers for the caller, so nobody can probe other people's status.
create or replace function public.is_banned()
returns boolean language sql stable security definer set search_path = public, auth as $$
  select coalesce((select u.banned_until > now() from auth.users u where u.id = auth.uid()), false);
$$;

-- ── stories: server-side text filter + auto-approval ──────────────────
create or replace function public.story_text_ok(p text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare
  t text := translate(lower(coalesce(p, '')), 'ё0@1$', 'еoois');
  w text;
begin
  if p is null or p = '' then return true; end if;
  if p ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}' then return false; end if;           -- e-mail
  if p ~* '(https?://|www\.|t\.me/|\.(com|ru|tj|org|net)\y)' then return false; end if; -- links
  if regexp_replace(p, '\D', '', 'g') ~ '\d{8,}' and p ~ '\d[\d\s().-]{6,}\d' then return false; end if; -- phone numbers
  if t ~ '(f[\s.*_-]*u[\s.*_-]*c[\s.*_-]*k|shit|bitch|cunt|whore|slut|fag|nigg|retard|kys|kill\s*your\s*self|ху[йеёия]|пизд|(^|[^а-яa-z])еб[ауил]|(^|[^а-яa-z])бля|(^|[^а-яa-z])сук[аи]([^а-я]|$)|мудак|пид[оа]р|долбо[её]б|уеб[ао]к|убей\s*себя|суицид|suicide)' then
    return false;
  end if;
  for w in select lower(btrim(x)) from jsonb_array_elements_text(coalesce(app_setting('blocked_words'), '[]'::jsonb)) as x loop
    if char_length(w) >= 2 and position(w in t) > 0 then return false; end if;
  end loop;
  return true;
end $$;

create or replace function public.story_daily_limit()
returns integer language sql stable security definer set search_path = public as $$
  select coalesce(nullif(app_setting('stories') ->> 'daily_limit', '')::int, 3);
$$;

create or replace function public.map_pins_before_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare mode text := coalesce(app_setting('stories') ->> 'auto_approve', 'text');
begin
  if auth.uid() is null then return new; end if;   -- dashboard / service inserts are left alone
  new.is_approved := false;
  if not feature_on('stories') then raise exception 'stories_paused'; end if;
  if new.media_url is not null and not feature_on('media') then raise exception 'media_paused'; end if;
  if (mode = 'all' or (mode = 'text' and new.media_url is null))
     and story_text_ok(new.story) and story_text_ok(new.place_name) then
    new.is_approved := true;
  end if;
  return new;
end $$;
drop trigger if exists map_pins_auto_approve on public.map_pins;
create trigger map_pins_auto_approve before insert on public.map_pins
  for each row execute function public.map_pins_before_insert();

-- is_approved can't be sent by the app (no column privilege) and the trigger sets it,
-- so the insert rule checks the author, bans and the daily limit.
drop policy if exists "Signed-in users submit pins for moderation" on public.map_pins;
create policy "Signed-in users submit pins for moderation"
  on public.map_pins for insert to authenticated
  with check (user_id = auth.uid() and not public.is_banned() and public.pins_in_last_day() < public.story_daily_limit());

-- Stories are for signed-in people only.
revoke all on public.map_pins from anon;
drop policy if exists "Public can read approved pins" on public.map_pins;
create policy "Public can read approved pins" on public.map_pins for select to authenticated using (is_approved = true);

-- Private messages: banned people and the chat switch.
drop policy if exists dm_write on public.direct_messages;
create policy dm_write on public.direct_messages for insert to authenticated
  with check (sender = auth.uid() and public.is_my_friendship(friendship_id)
              and not public.is_banned() and public.feature_on('chat')
              -- no phone numbers, e-mails or links in teen chats
              and body !~* '(\+?\d[\d\s().-]{7,}\d)|([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})|(https?://|www\.)'
              -- at most 30 messages a minute per person
              and (select count(*) from direct_messages d where d.sender = auth.uid() and d.created_at > now() - interval '1 minute') < 30);

-- ── uploads: random names only, 40 per hour, admins can remove ────────
create or replace function public.my_uploads_last_hour()
returns integer language sql stable security definer set search_path = public, storage as $$
  select count(*)::int from storage.objects o
  where o.owner_id = auth.uid()::text and o.created_at > now() - interval '1 hour';
$$;

drop policy if exists "avatar upload" on storage.objects;
create policy "avatar upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and name ~ '^[0-9a-f-]{36}\.jpg$'
              and not public.is_banned() and public.my_uploads_last_hour() < 40);

drop policy if exists "story media upload" on storage.objects;
create policy "story media upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'story-media' and name ~ '^[0-9a-f-]{36}\.(jpg|mp4|mov|webm)$'
              and not public.is_banned() and public.feature_on('media') and public.my_uploads_last_hour() < 40);

drop policy if exists "admins read media" on storage.objects;
create policy "admins read media" on storage.objects for select to authenticated
  using (bucket_id in ('story-media', 'avatars') and public.is_admin());
drop policy if exists "admins remove media" on storage.objects;
create policy "admins remove media" on storage.objects for delete to authenticated
  using (bucket_id in ('story-media', 'avatars') and public.is_admin());

-- ── feature switches the database enforces too ────────────────────────
create or replace function public.guard_feature()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not feature_on(tg_argv[0]) then
    raise exception '%_paused', tg_argv[0];
  end if;
  return new;
end $$;
drop trigger if exists friend_requests_switch on public.friend_requests;
create trigger friend_requests_switch before insert on public.friend_requests
  for each row execute function public.guard_feature('friend_requests');
drop trigger if exists friendships_switch on public.friendships;
create trigger friendships_switch before insert on public.friendships
  for each row execute function public.guard_feature('friend_requests');
drop trigger if exists friend_locations_switch on public.friend_locations;
create trigger friend_locations_switch before insert or update on public.friend_locations
  for each row execute function public.guard_feature('live_location');

-- Calls: only the two friends, not banned, and only while calls are switched on.
do $$
begin
  if to_regclass('realtime.messages') is null then return; end if;
  execute 'drop policy if exists "friends can listen to call channel" on realtime.messages';
  execute 'drop policy if exists "friends can send on call channel" on realtime.messages';
  execute $p$
    create policy "friends can listen to call channel" on realtime.messages for select to authenticated
    using (case when realtime.topic() ~ '^call:[0-9a-f-]{36}$'
                then public.is_my_friendship(substring(realtime.topic() from 6)::uuid) and public.feature_on('calls') and not public.is_banned()
                else false end)
  $p$;
  execute $p$
    create policy "friends can send on call channel" on realtime.messages for insert to authenticated
    with check (case when realtime.topic() ~ '^call:[0-9a-f-]{36}$'
                     then public.is_my_friendship(substring(realtime.topic() from 6)::uuid) and public.feature_on('calls') and not public.is_banned()
                     else false end)
  $p$;
end $$;

-- ── admin: overview ───────────────────────────────────────────────────
create or replace function public.admin_overview()
returns json language plpgsql stable security definer set search_path = public, auth as $$
begin
  perform assert_admin();
  return json_build_object(
    'users',        (select count(*) from auth.users),
    'users_24h',    (select count(*) from auth.users where created_at > now() - interval '1 day'),
    'users_7d',     (select count(*) from auth.users where created_at > now() - interval '7 days'),
    'active_24h',   (select count(*) from auth.users where last_sign_in_at > now() - interval '1 day'),
    'banned',       (select count(*) from auth.users where banned_until > now()),
    'stories',      (select count(*) from map_pins where is_approved),
    'stories_24h',  (select count(*) from map_pins where created_at > now() - interval '1 day'),
    'pending',      (select count(*) from map_pins where not is_approved),
    'reports_open', (select count(*) from content_reports where status = 'open'),
    'friendships',  (select count(*) from friendships),
    'messages_24h', (select count(*) from direct_messages where created_at > now() - interval '1 day'),
    'signups_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from auth.users
                             where created_at > now() - interval '14 days' group by 1) d),
    'stories_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from map_pins
                             where created_at > now() - interval '14 days' group by 1) d)
  );
end $$;

-- ── admin: stories ────────────────────────────────────────────────────
drop function if exists public.admin_stories(text, integer, timestamptz);
create function public.admin_stories(p_status text default 'pending', p_limit integer default 60, p_before timestamptz default null)
returns table (id uuid, created_at timestamptz, is_approved boolean, emotion text, story text, place_name text,
               city text, media_url text, media_type text, avatar text, user_id uuid, username text, open_reports integer)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  perform assert_admin();
  return query
    select m.id, m.created_at, m.is_approved, m.emotion, m.story, m.place_name, m.city, m.media_url, m.media_type, m.avatar,
           m.user_id, p.username,
           (select count(*)::int from content_reports r where r.kind = 'story' and r.target = m.id::text and r.status = 'open')
    from map_pins m left join profiles p on p.user_id = m.user_id
    where (p_status = 'all' or (p_status = 'pending' and not m.is_approved) or (p_status = 'live' and m.is_approved))
      and (p_before is null or m.created_at < p_before)
    order by m.created_at desc
    limit least(greatest(coalesce(p_limit, 60), 1), 200);
end $$;

-- Returns the storage file name of a deleted story's photo/video so the panel can remove it.
create or replace function public.admin_moderate_story(p_id uuid, p_action text)
returns text language plpgsql security definer set search_path = public as $$
declare media text;
begin
  perform assert_admin();
  if p_action = 'approve' then
    update map_pins set is_approved = true where id = p_id;
    update content_reports set status = 'dismissed' where kind = 'story' and target = p_id::text and status = 'open';
  elsif p_action = 'hide' then
    update map_pins set is_approved = false where id = p_id;
  elsif p_action = 'delete' then
    delete from map_pins where id = p_id returning media_url into media;
    update content_reports set status = 'resolved' where kind = 'story' and target = p_id::text and status = 'open';
  else
    raise exception 'invalid';
  end if;
  perform admin_note('story_' || p_action, p_id::text, null);
  return substring(media from '/story-media/([0-9a-f-]{36}\.[a-z0-9]+)$');
end $$;

-- ── admin: reports ────────────────────────────────────────────────────
drop function if exists public.admin_reports(text, integer);
create function public.admin_reports(p_status text default 'open', p_limit integer default 100)
returns table (id uuid, created_at timestamptz, kind text, target text, reason text, status text,
               reporter_username text, target_user uuid, target_username text,
               story text, story_media text, story_approved boolean, same_target integer)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  perform assert_admin();
  return query
    select r.id, r.created_at, r.kind, r.target, r.reason, r.status,
           rp.username, r.target_user, tp.username,
           m.story, m.media_url, m.is_approved,
           (select count(*)::int from content_reports x where x.kind = r.kind and x.target = r.target and x.status = 'open')
    from content_reports r
    left join profiles rp on rp.user_id = r.reporter
    left join profiles tp on tp.user_id = r.target_user
    left join map_pins m on r.kind = 'story' and m.id::text = r.target
    where p_status = 'all' or r.status = p_status
    order by r.created_at desc
    limit least(greatest(coalesce(p_limit, 100), 1), 300);
end $$;

-- Closes every open report about the same thing.
create or replace function public.admin_resolve_report(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare k text; tg text;
begin
  perform assert_admin();
  if p_status not in ('resolved', 'dismissed') then raise exception 'invalid'; end if;
  select kind, target into k, tg from content_reports where id = p_id;
  if k is null then raise exception 'not_found'; end if;
  update content_reports set status = p_status where kind = k and target = tg and status = 'open';
  perform admin_note('report_' || p_status, p_id::text, jsonb_build_object('kind', k, 'target', tg));
end $$;

-- ── admin: people ─────────────────────────────────────────────────────
drop function if exists public.admin_users(text, integer);
create function public.admin_users(p_query text default '', p_limit integer default 100)
returns table (id uuid, email text, username text, created_at timestamptz, last_sign_in_at timestamptz,
               banned_until timestamptz, stories integer, reports integer, friends integer, is_admin boolean, is_private boolean)
language plpgsql stable security definer set search_path = public, auth as $$
#variable_conflict use_column
declare q text := lower(btrim(coalesce(p_query, '')));
begin
  perform assert_admin();
  q := regexp_replace(q, '^@', '');
  return query
    select u.id, u.email::text, p.username, u.created_at, u.last_sign_in_at, u.banned_until,
           (select count(*)::int from map_pins m where m.user_id = u.id),
           (select count(*)::int from content_reports r where r.target_user = u.id),
           (select count(*)::int from friendships f where u.id in (f.user_a, f.user_b)),
           exists (select 1 from admins a where a.user_id = u.id),
           coalesce(p.is_private, true)
    from auth.users u left join profiles p on p.user_id = u.id
    where q = '' or u.id::text = q or lower(u.email) like '%' || q || '%' or lower(coalesce(p.username, '')) like '%' || q || '%'
    order by u.created_at desc
    limit least(greatest(coalesce(p_limit, 100), 1), 300);
end $$;

create or replace function public.admin_ban_user(p_user uuid, p_days integer, p_hide_stories boolean default true)
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  perform assert_admin();
  if p_user = auth.uid() or exists (select 1 from admins where user_id = p_user) then raise exception 'cannot_ban_admin'; end if;
  update auth.users
     set banned_until = case when coalesce(p_days, 0) > 0 then now() + make_interval(days => p_days) else now() + interval '100 years' end
   where id = p_user;
  if not found then raise exception 'not_found'; end if;
  begin
    delete from auth.sessions where user_id = p_user;   -- signs them out everywhere
  exception when others then null;
  end;
  if coalesce(p_hide_stories, true) then
    update map_pins set is_approved = false where user_id = p_user;
  end if;
  delete from friend_locations where user_id = p_user;
  update content_reports set status = 'resolved' where target_user = p_user and status = 'open';
  perform admin_note('ban', p_user::text, jsonb_build_object('days', p_days, 'hide_stories', p_hide_stories));
end $$;

create or replace function public.admin_unban_user(p_user uuid)
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  perform assert_admin();
  update auth.users set banned_until = null where id = p_user;
  perform admin_note('unban', p_user::text, null);
end $$;

-- Deletes the account and everything it posted. Returns its storage files so the panel can remove them.
create or replace function public.admin_delete_user(p_user uuid)
returns text[] language plpgsql security definer set search_path = public, auth as $$
declare files text[];
begin
  perform assert_admin();
  if p_user = auth.uid() or exists (select 1 from admins where user_id = p_user) then raise exception 'cannot_delete_admin'; end if;
  select coalesce(array_agg(f), '{}') into files from (
    select 'story-media/' || substring(media_url from '/story-media/([0-9a-f-]{36}\.[a-z0-9]+)$') as f
      from map_pins where user_id = p_user and media_url is not null
    union all
    select 'avatars/' || substring(photo_url from '/avatars/([0-9a-f-]{36}\.jpg)$')
      from profiles where user_id = p_user and photo_url is not null
  ) s where f is not null;
  delete from auth.users where id = p_user;
  if not found then raise exception 'not_found'; end if;
  perform admin_note('delete_user', p_user::text, null);
  return files;
end $$;

drop function if exists public.admin_activity(integer);
create function public.admin_activity(p_limit integer default 50)
returns table (created_at timestamptz, admin_email text, action text, target text, details jsonb)
language plpgsql stable security definer set search_path = public, auth as $$
#variable_conflict use_column
begin
  perform assert_admin();
  return query
    select l.created_at, u.email::text, l.action, l.target, l.details
    from admin_log l left join auth.users u on u.id = l.admin_id
    order by l.created_at desc
    limit least(greatest(coalesce(p_limit, 50), 1), 300);
end $$;

-- ── hardening ─────────────────────────────────────────────────────────
-- 1. Every function in public gets a fixed search_path (blocks search_path hijacking).
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
      and (p.proconfig is null or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%'))
  loop
    execute format('alter function %s set search_path = public', r.sig);
  end loop;
end $$;

-- 2. Signed-out visitors may only read the live settings.
revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;
grant select (key, value, updated_at) on public.app_settings to anon;

-- 3. No function runs for signed-out visitors; signed-in people can call the app's functions,
--    but not the internal helpers.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;
revoke execute on function public.admin_note(text, text, jsonb) from authenticated;
revoke execute on function public.map_pins_before_insert() from authenticated;
revoke execute on function public.guard_feature() from authenticated;
-- internal helpers: only used inside other functions, never called by the app directly
revoke execute on function public.assert_admin() from authenticated;
revoke execute on function public.hide_reported_message() from authenticated;
revoke execute on function public.is_blocked_between(uuid, uuid) from authenticated;
revoke execute on function public.mutual_handles(uuid) from authenticated;
revoke execute on function public.my_friend_ids() from authenticated;

-- 4. Functions created later don't become callable by signed-out visitors by default.
do $$ begin
  alter default privileges in schema public revoke execute on functions from public, anon;
exception when others then null;
end $$;

-- ════════ 015_stories_chat ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 015 · stories that live 24 h, views, reactions, sharing,
-- archive, streaks, question of the day, real chats (read receipts,
-- replies, reactions, unsend, typing), activity status.
-- Non-destructive: only adds columns, tables and functions. Safe to re-run.
-- ════════════════════════════════════════════════════════════════════

-- ── settings: story lifetime + question of the day ────────────────────
alter table public.app_settings drop constraint if exists app_settings_key_check;
alter table public.app_settings add constraint app_settings_key_check
  check (key in ('announcement', 'maintenance', 'features', 'stories', 'support_email', 'refresh', 'blocked_words', 'prompt'));
insert into public.app_settings (key, value) values ('prompt', '{"on": false, "en": "", "ru": ""}') on conflict (key) do nothing;
update public.app_settings set value = value || '{"lifetime_hours": 24}'::jsonb
  where key = 'stories' and not (value ? 'lifetime_hours');

-- Stories older than this are no longer on the map or in story rings (0 h = forever).
create or replace function public.story_lifetime_hours()
returns integer language sql stable security definer set search_path = public as $$
  select coalesce(nullif(app_setting('stories') ->> 'lifetime_hours', '')::int, 24);
$$;
create or replace function public.story_cutoff()
returns timestamptz language sql stable security definer set search_path = public as $$
  select case when story_lifetime_hours() <= 0 then '-infinity'::timestamptz
              else now() - make_interval(hours => story_lifetime_hours()) end;
$$;

create or replace function public.admin_set_setting(p_key text, p_value jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform assert_admin();
  if p_value is null or pg_column_size(p_value) > 16000 then raise exception 'invalid'; end if;
  if p_key in ('announcement', 'maintenance', 'features', 'stories', 'refresh', 'prompt') and jsonb_typeof(p_value) <> 'object' then raise exception 'invalid'; end if;
  if p_key = 'blocked_words' and (jsonb_typeof(p_value) <> 'array' or jsonb_array_length(p_value) > 500) then raise exception 'invalid'; end if;
  if p_key = 'support_email' and (jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}' <> '' and p_value #>> '{}' !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$')) then
    raise exception 'invalid';
  end if;
  if p_key = 'stories' and (
       coalesce(p_value ->> 'auto_approve', '') not in ('off', 'text', 'all')
       or coalesce(p_value ->> 'daily_limit', '') !~ '^\d{1,2}$'
       or (p_value ->> 'daily_limit')::int not between 1 and 50
       or coalesce(p_value ->> 'lifetime_hours', '24') !~ '^\d{1,3}$'
       or coalesce(p_value ->> 'lifetime_hours', '24')::int not in (0, 6, 12, 24, 48, 72, 168)) then
    raise exception 'invalid';
  end if;
  if p_key = 'prompt' and (char_length(coalesce(p_value ->> 'en', '')) > 120 or char_length(coalesce(p_value ->> 'ru', '')) > 120) then
    raise exception 'invalid';
  end if;
  insert into app_settings (key, value, updated_at, updated_by) values (p_key, p_value, now(), auth.uid())
  on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = auth.uid();
  perform admin_note('setting', p_key, p_value);
end $$;

-- ── stories: prompt sticker, profile visibility, lifetime ─────────────
alter table public.map_pins add column if not exists prompt text;
alter table public.map_pins drop constraint if exists map_pins_prompt_check;
alter table public.map_pins add constraint map_pins_prompt_check check (prompt is null or char_length(prompt) between 1 and 120);
alter table public.map_pins add column if not exists hidden_from_profile boolean not null default false;
create index if not exists map_pins_recent_idx on public.map_pins (created_at desc) where is_approved;
grant insert (prompt) on public.map_pins to authenticated;
grant select (prompt, hidden_from_profile) on public.map_pins to authenticated;

-- the map only shows stories within their lifetime (your own stay visible to you)
drop policy if exists "Public can read approved pins" on public.map_pins;
create policy "Public can read approved pins" on public.map_pins for select to authenticated
  using (is_approved = true and created_at > (select public.story_cutoff()));

create or replace function public.map_pins_before_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare mode text := coalesce(app_setting('stories') ->> 'auto_approve', 'text');
begin
  if auth.uid() is null then return new; end if;
  new.is_approved := false;
  new.hidden_from_profile := false;
  if not feature_on('stories') then raise exception 'stories_paused'; end if;
  if new.media_url is not null and not feature_on('media') then raise exception 'media_paused'; end if;
  if (mode = 'all' or (mode = 'text' and new.media_url is null))
     and story_text_ok(new.story) and story_text_ok(new.place_name) and story_text_ok(new.prompt) then
    new.is_approved := true;
  end if;
  return new;
end $$;

-- Friends' stories on the map (any country), only while they're live.
create or replace function public.friends_pins()
returns table (id uuid, latitude double precision, longitude double precision, city text, emotion text, story text,
               language text, created_at timestamptz, place_name text, avatar text, media_url text, media_type text, friend_handle text)
language sql stable security definer set search_path = public as $$
  select m.id, m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name,
         m.avatar, m.media_url, m.media_type, coalesce(h.handle, '@' || p.username, 'Friend')
  from map_pins m
  left join chat_handles h on h.user_id = m.user_id
  left join profiles p on p.user_id = m.user_id
  where m.is_approved and m.user_id in (select my_friend_ids())
    and m.avatar is not null            -- stories posted anonymously stay anonymous, even to friends
    and m.created_at > story_cutoff()
  order by m.created_at desc
  limit 300;
$$;

-- ── views & reactions ─────────────────────────────────────────────────
create table if not exists public.story_views (
  story_id  uuid not null references public.map_pins (id) on delete cascade,
  viewer    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  viewed_at timestamptz not null default now(),
  primary key (story_id, viewer)
);
create index if not exists story_views_viewer on public.story_views (viewer, viewed_at desc);
alter table public.story_views enable row level security;
revoke all on public.story_views from anon, authenticated;

create table if not exists public.story_reactions (
  story_id   uuid not null references public.map_pins (id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  emoji      text not null check (emoji in ('❤️', '🔥', '😂', '😮', '😢', '👏', '🤝')),
  created_at timestamptz not null default now(),
  primary key (story_id, user_id)
);
create index if not exists story_reactions_recent on public.story_reactions (created_at desc);
alter table public.story_reactions enable row level security;
revoke all on public.story_reactions from anon, authenticated;

-- Stories of the people you're friends with, wherever they are in the world.
drop function if exists public.friends_stories();
create function public.friends_stories()
returns table (id uuid, friendship_id uuid, handle text, username text, author_avatar text, photo_url text,
               latitude double precision, longitude double precision, city text, emotion text, story text, language text,
               created_at timestamptz, place_name text, avatar text, media_url text, media_type text, prompt text,
               seen boolean, my_reaction text)
language sql stable security definer set search_path = public as $$
  select m.id, f.id, coalesce(h.handle, '@' || p.username, 'Friend'), p.username, p.avatar, p.photo_url,
         m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name,
         m.avatar, m.media_url, m.media_type, m.prompt,
         exists (select 1 from story_views v where v.story_id = m.id and v.viewer = auth.uid()),
         (select r.emoji from story_reactions r where r.story_id = m.id and r.user_id = auth.uid())
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join map_pins m on m.user_id = o.other
  left join chat_handles h on h.user_id = o.other
  left join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
    and m.is_approved and m.avatar is not null
    and m.created_at > story_cutoff()
  order by f.id, m.created_at asc
  limit 500;
$$;

create or replace function public.mark_stories_seen(p_ids uuid[])
returns void language sql security definer set search_path = public as $$
  insert into story_views (story_id, viewer)
  select m.id, auth.uid() from map_pins m
  where auth.uid() is not null and m.id = any (p_ids[1:60]) and m.is_approved and m.user_id is distinct from auth.uid()
  on conflict do nothing;
$$;

create or replace function public.react_to_story(p_story uuid, p_emoji text)
returns void language plpgsql security definer set search_path = public as $$
declare
  author uuid;
  anon boolean;
  prev text;
  fid uuid;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if is_banned() then raise exception 'banned'; end if;
  select user_id, avatar is null into author, anon from map_pins
   where id = p_story and is_approved and (created_at > story_cutoff() or user_id = auth.uid());
  if not found then raise exception 'not_found'; end if;
  if author = auth.uid() then raise exception 'own_story'; end if;
  select emoji into prev from story_reactions where story_id = p_story and user_id = auth.uid();
  if p_emoji is null then
    delete from story_reactions where story_id = p_story and user_id = auth.uid();
    return;
  end if;
  insert into story_views (story_id, viewer) values (p_story, auth.uid()) on conflict do nothing;
  insert into story_reactions (story_id, user_id, emoji) values (p_story, auth.uid(), p_emoji)
  on conflict (story_id, user_id) do update set emoji = excluded.emoji, created_at = now();
  -- like Instagram: a reaction to a friend's (named) story also lands in your chat with them
  if prev is distinct from p_emoji and not anon and author is not null and feature_on('chat') then
    select f.id into fid from friendships f where f.user_a = least(auth.uid(), author) and f.user_b = greatest(auth.uid(), author);
    if fid is not null then
      insert into direct_messages (friendship_id, sender, body, kind, story_id) values (fid, auth.uid(), p_emoji, 'reaction', p_story);
    end if;
  end if;
end $$;

-- Who saw your story: friends by name, everyone else as a number.
create or replace function public.story_viewers(p_story uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if not exists (select 1 from map_pins where id = p_story and user_id = me) then raise exception 'not_found'; end if;
  return json_build_object(
    'total', (select count(*) from story_views where story_id = p_story),
    'reactions', coalesce((select json_object_agg(x.emoji, x.n) from (select emoji, count(*) as n from story_reactions where story_id = p_story group by emoji) x), '{}'::json),
    'viewers', coalesce((select json_agg(v order by v.viewed_at desc) from (
        select coalesce(h.handle, '@' || p.username, 'Friend') as handle, p.username, p.avatar, p.photo_url as photo, sv.viewed_at,
               (select r.emoji from story_reactions r where r.story_id = p_story and r.user_id = sv.viewer) as emoji
        from story_views sv
        join friendships f on f.user_a = least(me, sv.viewer) and f.user_b = greatest(me, sv.viewer)
        left join chat_handles h on h.user_id = sv.viewer
        left join profiles p on p.user_id = sv.viewer
        where sv.story_id = p_story
        order by sv.viewed_at desc
        limit 100) v), '[]'::json),
    'others', (select count(*) from story_views sv where sv.story_id = p_story
               and not exists (select 1 from friendships f where f.user_a = least(me, sv.viewer) and f.user_b = greatest(me, sv.viewer)))
  );
end $$;

-- ── your archive: everything you ever shared ──────────────────────────
drop function if exists public.my_stories(boolean, timestamptz, integer);
create function public.my_stories(p_live_only boolean default false, p_before timestamptz default null, p_limit integer default 60)
returns table (id uuid, latitude double precision, longitude double precision, city text, emotion text, story text, language text,
               created_at timestamptz, place_name text, avatar text, media_url text, media_type text, prompt text,
               is_approved boolean, live boolean, hidden_from_profile boolean, views integer, reactions integer, top_reactions text[])
language sql stable security definer set search_path = public as $$
  select m.id, m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name, m.avatar,
         m.media_url, m.media_type, m.prompt, m.is_approved, m.created_at > story_cutoff(), m.hidden_from_profile,
         (select count(*)::int from story_views v where v.story_id = m.id),
         (select count(*)::int from story_reactions r where r.story_id = m.id),
         (select array_agg(z.emoji) from (select r.emoji from story_reactions r where r.story_id = m.id
                                           group by r.emoji order by count(*) desc limit 3) z)
  from map_pins m
  where auth.uid() is not null and m.user_id = auth.uid()
    and (not coalesce(p_live_only, false) or m.created_at > story_cutoff())
    and (p_before is null or m.created_at < p_before)
  order by m.created_at desc
  limit least(greatest(coalesce(p_limit, 60), 1), 200);
$$;

create or replace function public.set_story_profile(p_id uuid, p_hidden boolean)
returns void language sql security definer set search_path = public as $$
  update map_pins set hidden_from_profile = coalesce(p_hidden, false) where id = p_id and user_id = auth.uid();
$$;

-- Streaks, totals and progress for badges. p_tz: the phone's time zone, e.g. "Asia/Dushanbe".
create or replace function public.my_story_stats(p_tz text default 'UTC')
returns json language plpgsql stable security definer set search_path = public as $$
declare
  tz text := case when exists (select 1 from pg_timezone_names where name = p_tz) then p_tz else 'UTC' end;
  today date := (now() at time zone tz)::date;
  days date[];
  streak int := 0;
  best int := 0;
  run int := 0;
  prev date := null;
  d date;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select array_agg(x.day order by x.day desc) into days
    from (select distinct (created_at at time zone tz)::date as day from map_pins where user_id = auth.uid()) x;
  if days is not null then
    if days[1] >= today - 1 then
      streak := 1;
      for i in 2 .. array_length(days, 1) loop
        exit when days[i] <> days[i - 1] - 1;
        streak := streak + 1;
      end loop;
    end if;
    foreach d in array days loop
      if prev is not null and d = prev - 1 then run := run + 1; else run := 1; end if;
      best := greatest(best, run);
      prev := d;
    end loop;
  end if;
  return json_build_object(
    'total', (select count(*) from map_pins where user_id = auth.uid()),
    'streak', streak,
    'best', best,
    'posted_today', coalesce(days[1] = today, false),
    'views', (select count(*) from story_views v join map_pins m on m.id = v.story_id where m.user_id = auth.uid()),
    'reactions', (select count(*) from story_reactions r join map_pins m on m.id = r.story_id where m.user_id = auth.uid()),
    'places', (select count(distinct city) from map_pins where user_id = auth.uid()),
    'with_media', (select count(*) from map_pins where user_id = auth.uid() and media_url is not null)
  );
end $$;

-- One story by link or from a chat.
create or replace function public.get_story(p_id uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  m map_pins;
  fid uuid;
begin
  if me is null then raise exception 'not_signed_in'; end if;
  select * into m from map_pins where id = p_id;
  if not found then return null; end if;
  if not (m.user_id = me
          or (m.is_approved and (m.created_at > story_cutoff()
              or exists (select 1 from direct_messages dm where dm.story_id = p_id and is_my_friendship(dm.friendship_id))))) then
    return null;
  end if;
  select f.id into fid from friendships f where f.user_a = least(me, m.user_id) and f.user_b = greatest(me, m.user_id);
  return json_build_object(
    'id', m.id, 'latitude', m.latitude, 'longitude', m.longitude, 'city', m.city, 'emotion', m.emotion, 'story', m.story,
    'language', m.language, 'created_at', m.created_at, 'place_name', m.place_name, 'avatar', m.avatar,
    'media_url', m.media_url, 'media_type', m.media_type, 'prompt', m.prompt,
    'mine', m.user_id = me, 'live', m.is_approved and m.created_at > story_cutoff(),
    'seen', exists (select 1 from story_views v where v.story_id = p_id and v.viewer = me),
    'my_reaction', (select r.emoji from story_reactions r where r.story_id = p_id and r.user_id = me),
    'author', case when m.user_id <> me and m.avatar is not null and fid is not null then (
      select json_build_object('friendship_id', fid, 'handle', coalesce(h.handle, '@' || p.username, 'Friend'),
                               'username', p.username, 'avatar', p.avatar, 'photo', p.photo_url)
      from (select 1) one left join chat_handles h on h.user_id = m.user_id left join profiles p on p.user_id = m.user_id) end
  );
end $$;

create or replace function public.can_share_story(p_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from map_pins m where m.id = p_id and m.is_approved
                 and (m.user_id = auth.uid() or m.created_at > story_cutoff()));
$$;

-- Profiles show what people chose to keep there (stories posted anonymously never show).
create or replace function public.get_profile(p_user_ref uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare
  p profiles;
  friend boolean;
  can_see boolean;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  select * into p from profiles where user_id = p_user_ref;
  friend := p_user_ref in (select my_friend_ids());
  can_see := friend or not coalesce(p.is_private, true);
  return json_build_object(
    'handle', coalesce((select handle from chat_handles where user_id = p_user_ref), '@' || p.username, 'Someone'),
    'username', p.username,
    'avatar', p.avatar,
    'home_city', coalesce(p.home_city, 'other'),
    'is_private', coalesce(p.is_private, true),
    'is_friend', friend,
    'requested', exists (select 1 from friend_requests where from_user = auth.uid() and to_user = p_user_ref),
    'story_count', (select count(*) from map_pins where user_id = p_user_ref and is_approved and avatar is not null and not hidden_from_profile),
    'friend_count', case when can_see then (select count(*) from friendships where p_user_ref in (user_a, user_b)) end,
    'mutual', mutual_handles(p_user_ref),
    'stories', case when can_see then coalesce((
      select json_agg(s order by s.created_at desc) from (
        select id, latitude, longitude, city, emotion, story, language, created_at, place_name, avatar, media_url, media_type, prompt
        from map_pins
        where user_id = p_user_ref and is_approved and avatar is not null and not hidden_from_profile
        order by created_at desc limit 30
      ) s), '[]'::json) end
  );
end $$;

-- ── chats: kinds, replies, reactions, read receipts, unsend ───────────
alter table public.direct_messages add column if not exists kind text not null default 'text';
alter table public.direct_messages add column if not exists story_id uuid references public.map_pins (id) on delete set null;
alter table public.direct_messages add column if not exists reply_to uuid references public.direct_messages (id) on delete set null;
alter table public.direct_messages add column if not exists reaction text;
alter table public.direct_messages add column if not exists read_at timestamptz;
alter table public.direct_messages drop constraint if exists direct_messages_kind_check;
alter table public.direct_messages add constraint direct_messages_kind_check check (kind in ('text', 'story', 'reaction', 'deleted'));
alter table public.direct_messages drop constraint if exists direct_messages_body_check;
alter table public.direct_messages add constraint direct_messages_body_check
  check (char_length(body) <= 500 and (char_length(body) >= 1 or kind in ('story', 'deleted')));
alter table public.direct_messages drop constraint if exists direct_messages_reaction_check;
alter table public.direct_messages add constraint direct_messages_reaction_check
  check (reaction is null or reaction in ('❤️', '🔥', '😂', '😮', '😢', '👏', '🤝', '👍'));
create index if not exists direct_messages_unread on public.direct_messages (friendship_id, sender) where read_at is null;

revoke insert on public.direct_messages from authenticated;
grant insert (friendship_id, body, kind, story_id, reply_to) on public.direct_messages to authenticated;
grant select on public.direct_messages to authenticated;

create or replace function public.dm_reply_ok(p_reply uuid, p_friendship uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p_reply is null or exists (select 1 from direct_messages r where r.id = p_reply and r.friendship_id = p_friendship);
$$;

drop policy if exists dm_write on public.direct_messages;
create policy dm_write on public.direct_messages for insert to authenticated
  with check (sender = auth.uid() and public.is_my_friendship(friendship_id)
              and not public.is_banned() and public.feature_on('chat')
              and kind in ('text', 'story')
              and (kind <> 'story' or story_id is not null)
              and (story_id is null or public.can_share_story(story_id))
              and public.dm_reply_ok(reply_to, friendship_id)
              -- no phone numbers, e-mails or links in teen chats
              and body !~* '(\+?\d[\d\s().-]{7,}\d)|([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})|(https?://|www\.)'
              -- at most 30 messages a minute per person
              and (select count(*) from direct_messages d where d.sender = auth.uid() and d.created_at > now() - interval '1 minute') < 30);

-- Chat list in one call: last message and unread count for every friend.
drop function if exists public.dm_inbox();
create function public.dm_inbox()
returns table (friendship_id uuid, last_id uuid, last_body text, last_kind text, last_mine boolean,
               last_at timestamptz, last_read_at timestamptz, unread integer)
language sql stable security definer set search_path = public as $$
  select f.id, l.id, l.body, l.kind, l.sender = auth.uid(), l.created_at, l.read_at,
         (select count(*)::int from direct_messages u
           where u.friendship_id = f.id and u.sender <> auth.uid() and u.read_at is null and u.kind <> 'deleted')
  from friendships f
  left join lateral (select d.* from direct_messages d where d.friendship_id = f.id and d.kind <> 'deleted'
                     order by d.created_at desc limit 1) l on true
  where auth.uid() in (f.user_a, f.user_b);
$$;

create or replace function public.mark_thread_read(p_friendship uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not is_my_friendship(p_friendship) then return 0; end if;
  update direct_messages set read_at = now()
   where friendship_id = p_friendship and sender <> auth.uid() and read_at is null;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.react_to_message(p_id uuid, p_emoji text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_emoji is not null and p_emoji not in ('❤️', '🔥', '😂', '😮', '😢', '👏', '🤝', '👍') then raise exception 'invalid'; end if;
  update direct_messages set reaction = p_emoji
   where id = p_id and sender <> auth.uid() and kind <> 'deleted' and is_my_friendship(friendship_id);
end $$;

create or replace function public.unsend_message(p_id uuid)
returns void language sql security definer set search_path = public as $$
  update direct_messages set kind = 'deleted', body = '', story_id = null, reaction = null
   where id = p_id and sender = auth.uid();
$$;

-- ── activity status ("online", "active 5 min ago") ────────────────────
alter table public.profiles add column if not exists last_active_at timestamptz;
alter table public.profiles add column if not exists show_activity boolean not null default true;

create or replace function public.touch_presence()
returns void language sql security definer set search_path = public as $$
  insert into profiles (user_id, last_active_at) values (auth.uid(), now())
  on conflict (user_id) do update set last_active_at = now()
   where profiles.last_active_at is null or profiles.last_active_at < now() - interval '30 seconds';
$$;

-- Like Instagram: you see friends' activity only while you share your own.
drop function if exists public.friends_presence();
create function public.friends_presence()
returns table (friendship_id uuid, last_active_at timestamptz)
language sql stable security definer set search_path = public as $$
  select f.id, p.last_active_at
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
    and p.show_activity
    and coalesce((select me.show_activity from profiles me where me.user_id = auth.uid()), true);
$$;

create or replace function public.set_show_activity(p_on boolean)
returns void language sql security definer set search_path = public as $$
  insert into profiles (user_id, show_activity) values (auth.uid(), coalesce(p_on, true))
  on conflict (user_id) do update set show_activity = coalesce(p_on, true);
$$;

create or replace function public.my_settings()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('show_activity', coalesce((select show_activity from profiles where user_id = auth.uid()), true));
$$;

-- ── realtime: typing in chats uses a private channel per friendship ───
do $$
begin
  if to_regclass('realtime.messages') is null then return; end if;
  execute 'drop policy if exists "friends can listen to call channel" on realtime.messages';
  execute 'drop policy if exists "friends can send on call channel" on realtime.messages';
  execute $p$
    create policy "friends can listen to call channel" on realtime.messages for select to authenticated
    using (case when realtime.topic() ~ '^(call|dm):[0-9a-f-]{36}$'
                then public.is_my_friendship(split_part(realtime.topic(), ':', 2)::uuid) and not public.is_banned()
                     and public.feature_on(case when realtime.topic() like 'call:%' then 'calls' else 'chat' end)
                else false end)
  $p$;
  execute $p$
    create policy "friends can send on call channel" on realtime.messages for insert to authenticated
    with check (case when realtime.topic() ~ '^(call|dm):[0-9a-f-]{36}$'
                     then public.is_my_friendship(split_part(realtime.topic(), ':', 2)::uuid) and not public.is_banned()
                          and public.feature_on(case when realtime.topic() like 'call:%' then 'calls' else 'chat' end)
                     else false end)
  $p$;
end $$;

-- ── storage: you can remove your own photos and videos ────────────────
drop policy if exists "owners read own media" on storage.objects;
create policy "owners read own media" on storage.objects for select to authenticated
  using (bucket_id in ('story-media', 'avatars') and owner_id = auth.uid()::text);
drop policy if exists "owners remove own media" on storage.objects;
create policy "owners remove own media" on storage.objects for delete to authenticated
  using (bucket_id in ('story-media', 'avatars') and owner_id = auth.uid()::text);

-- ── admin: archive of every person, more numbers ──────────────────────
drop function if exists public.admin_stories(text, integer, timestamptz);
drop function if exists public.admin_stories(text, integer, timestamptz, uuid);
create function public.admin_stories(p_status text default 'pending', p_limit integer default 60,
                                     p_before timestamptz default null, p_user uuid default null)
returns table (id uuid, created_at timestamptz, is_approved boolean, live boolean, emotion text, story text, place_name text,
               city text, media_url text, media_type text, avatar text, prompt text, hidden_from_profile boolean,
               user_id uuid, username text, email text, open_reports integer, views integer, reactions integer)
language plpgsql stable security definer set search_path = public, auth as $$
#variable_conflict use_column
declare cut timestamptz := story_cutoff();
begin
  perform assert_admin();
  return query
    select m.id, m.created_at, m.is_approved, (m.is_approved and m.created_at > cut), m.emotion, m.story, m.place_name, m.city,
           m.media_url, m.media_type, m.avatar, m.prompt, m.hidden_from_profile,
           m.user_id, p.username, u.email::text,
           (select count(*)::int from content_reports r where r.kind = 'story' and r.target = m.id::text and r.status = 'open'),
           (select count(*)::int from story_views v where v.story_id = m.id),
           (select count(*)::int from story_reactions x where x.story_id = m.id)
    from map_pins m
    left join profiles p on p.user_id = m.user_id
    left join auth.users u on u.id = m.user_id
    where (p_user is null or m.user_id = p_user)
      and (p_status = 'all'
           or (p_status = 'pending' and not m.is_approved)
           or (p_status = 'live' and m.is_approved and m.created_at > cut)
           or (p_status = 'archive' and m.is_approved and m.created_at <= cut))
      and (p_before is null or m.created_at < p_before)
    order by m.created_at desc
    limit least(greatest(coalesce(p_limit, 60), 1), 200);
end $$;

create or replace function public.admin_overview()
returns json language plpgsql stable security definer set search_path = public, auth as $$
begin
  perform assert_admin();
  return json_build_object(
    'users',        (select count(*) from auth.users),
    'users_24h',    (select count(*) from auth.users where created_at > now() - interval '1 day'),
    'users_7d',     (select count(*) from auth.users where created_at > now() - interval '7 days'),
    'active_24h',   (select count(*) from profiles where last_active_at > now() - interval '1 day'),
    'online_now',   (select count(*) from profiles where last_active_at > now() - interval '3 minutes'),
    'banned',       (select count(*) from auth.users where banned_until > now()),
    'stories',      (select count(*) from map_pins where is_approved and created_at > story_cutoff()),
    'stories_all',  (select count(*) from map_pins),
    'stories_24h',  (select count(*) from map_pins where created_at > now() - interval '1 day'),
    'pending',      (select count(*) from map_pins where not is_approved),
    'reports_open', (select count(*) from content_reports where status = 'open'),
    'friendships',  (select count(*) from friendships),
    'messages_24h', (select count(*) from direct_messages where created_at > now() - interval '1 day'),
    'views_24h',    (select count(*) from story_views where viewed_at > now() - interval '1 day'),
    'reactions_24h',(select count(*) from story_reactions where created_at > now() - interval '1 day'),
    'signups_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from auth.users
                             where created_at > now() - interval '14 days' group by 1) d),
    'stories_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from map_pins
                             where created_at > now() - interval '14 days' group by 1) d)
  );
end $$;

drop function if exists public.admin_users(text, integer);
create function public.admin_users(p_query text default '', p_limit integer default 100)
returns table (id uuid, email text, username text, created_at timestamptz, last_sign_in_at timestamptz, last_active_at timestamptz,
               banned_until timestamptz, stories integer, reports integer, friends integer, is_admin boolean, is_private boolean)
language plpgsql stable security definer set search_path = public, auth as $$
#variable_conflict use_column
declare q text := lower(btrim(coalesce(p_query, '')));
begin
  perform assert_admin();
  q := regexp_replace(q, '^@', '');
  return query
    select u.id, u.email::text, p.username, u.created_at, u.last_sign_in_at, p.last_active_at, u.banned_until,
           (select count(*)::int from map_pins m where m.user_id = u.id),
           (select count(*)::int from content_reports r where r.target_user = u.id),
           (select count(*)::int from friendships f where u.id in (f.user_a, f.user_b)),
           exists (select 1 from admins a where a.user_id = u.id),
           coalesce(p.is_private, true)
    from auth.users u left join profiles p on p.user_id = u.id
    where q = '' or u.id::text = q or lower(u.email) like '%' || q || '%' or lower(coalesce(p.username, '')) like '%' || q || '%'
    order by coalesce(p.last_active_at, u.created_at) desc
    limit least(greatest(coalesce(p_limit, 100), 1), 300);
end $$;

-- ── permissions for everything above ──────────────────────────────────
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;
revoke execute on function public.admin_note(text, text, jsonb) from authenticated;
revoke execute on function public.map_pins_before_insert() from authenticated;
revoke execute on function public.guard_feature() from authenticated;
revoke execute on function public.assert_admin() from authenticated;
revoke execute on function public.hide_reported_message() from authenticated;
revoke execute on function public.is_blocked_between(uuid, uuid) from authenticated;
revoke execute on function public.mutual_handles(uuid) from authenticated;
revoke execute on function public.my_friend_ids() from authenticated;


-- ════════ 016_culture_social ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 016 · Culture Bridge, notes, polls, editing messages
--   • Culture Bridge: where you're from, weekly culture questions,
--     answers grouped by country, opt-in "meet someone from another
--     country" with a hello note on the friend request.
--   • Notes (like Instagram): a 60-character note your friends see for 24 h.
--   • Poll sticker on stories: two answers, friends vote, everyone sees %.
--   • Edit a sent message for 15 minutes (like Telegram / Instagram).
-- Non-destructive: only adds columns, tables and functions. Safe to re-run.
-- ════════════════════════════════════════════════════════════════════

-- ── where you're from + open to culture exchange ──────────────────────
alter table public.profiles add column if not exists country text;
alter table public.profiles drop constraint if exists profiles_country_check;
alter table public.profiles add constraint profiles_country_check check (country is null or country ~ '^[A-Z]{2}$');
alter table public.profiles add column if not exists culture_open boolean not null default false;

create or replace function public.set_culture_profile(p_country text, p_open boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if p_country is not null and p_country !~ '^[A-Z]{2}$' then raise exception 'invalid'; end if;
  insert into profiles (user_id, country, culture_open) values (auth.uid(), p_country, coalesce(p_open, false) and p_country is not null)
  on conflict (user_id) do update set country = excluded.country, culture_open = coalesce(p_open, false) and excluded.country is not null;
end $$;

-- ── stories: culture theme + poll sticker ─────────────────────────────
alter table public.map_pins add column if not exists culture text;
alter table public.map_pins drop constraint if exists map_pins_culture_check;
alter table public.map_pins add constraint map_pins_culture_check
  check (culture is null or culture in ('food', 'holidays', 'school', 'music', 'family', 'places', 'language', 'sports'));
alter table public.map_pins add column if not exists poll jsonb;
alter table public.map_pins drop constraint if exists map_pins_poll_check;
alter table public.map_pins add constraint map_pins_poll_check check (
  poll is null or (
    jsonb_typeof(poll) = 'object'
    and jsonb_typeof(poll -> 'a') = 'string' and char_length(poll ->> 'a') between 1 and 24
    and jsonb_typeof(poll -> 'b') = 'string' and char_length(poll ->> 'b') between 1 and 24
    and (poll -> 'q' is null or (jsonb_typeof(poll -> 'q') = 'string' and char_length(poll ->> 'q') <= 80))
    and (poll - 'q' - 'a' - 'b') = '{}'::jsonb));
create index if not exists map_pins_culture_idx on public.map_pins (culture, created_at desc) where culture is not null and is_approved;
grant insert (culture, poll) on public.map_pins to authenticated;
grant select (culture, poll) on public.map_pins to authenticated;

create or replace function public.map_pins_before_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare mode text := coalesce(app_setting('stories') ->> 'auto_approve', 'text');
begin
  if auth.uid() is null then return new; end if;
  new.is_approved := false;
  new.hidden_from_profile := false;
  if not feature_on('stories') then raise exception 'stories_paused'; end if;
  if new.media_url is not null and not feature_on('media') then raise exception 'media_paused'; end if;
  if (mode = 'all' or (mode = 'text' and new.media_url is null))
     and story_text_ok(new.story) and story_text_ok(new.place_name) and story_text_ok(new.prompt)
     and story_text_ok(new.poll ->> 'q') and story_text_ok(new.poll ->> 'a') and story_text_ok(new.poll ->> 'b') then
    new.is_approved := true;
  end if;
  return new;
end $$;

create table if not exists public.story_poll_votes (
  story_id   uuid not null references public.map_pins (id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  choice     smallint not null check (choice in (0, 1)),
  created_at timestamptz not null default now(),
  primary key (story_id, user_id)
);
alter table public.story_poll_votes enable row level security;
revoke all on public.story_poll_votes from anon, authenticated;

create or replace function public.story_poll(p_story uuid)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'a', (select count(*) from story_poll_votes where story_id = p_story and choice = 0),
    'b', (select count(*) from story_poll_votes where story_id = p_story and choice = 1),
    'mine', (select choice from story_poll_votes where story_id = p_story and user_id = auth.uid()))
  where exists (select 1 from map_pins m where m.id = p_story and m.poll is not null
                and (m.user_id = auth.uid() or m.is_approved));
$$;

create or replace function public.vote_poll(p_story uuid, p_choice integer)
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if is_banned() then raise exception 'banned'; end if;
  if p_choice not in (0, 1) then raise exception 'invalid'; end if;
  if not exists (select 1 from map_pins m where m.id = p_story and m.poll is not null and m.is_approved
                 and m.user_id is distinct from auth.uid()
                 and (m.created_at > story_cutoff() or (m.culture is not null and m.created_at > now() - interval '30 days'))) then
    raise exception 'not_found';
  end if;
  insert into story_poll_votes (story_id, user_id, choice) values (p_story, auth.uid(), p_choice)
  on conflict (story_id, user_id) do update set choice = excluded.choice, created_at = now();
  insert into story_views (story_id, viewer) values (p_story, auth.uid()) on conflict do nothing;
  return story_poll(p_story);
end $$;

-- friends' stories, one story and your archive now carry the poll and the culture theme
drop function if exists public.friends_stories();
create function public.friends_stories()
returns table (id uuid, friendship_id uuid, handle text, username text, author_avatar text, photo_url text,
               latitude double precision, longitude double precision, city text, emotion text, story text, language text,
               created_at timestamptz, place_name text, avatar text, media_url text, media_type text, prompt text,
               seen boolean, my_reaction text, poll jsonb, culture text)
language sql stable security definer set search_path = public as $$
  select m.id, f.id, coalesce(h.handle, '@' || p.username, 'Friend'), p.username, p.avatar, p.photo_url,
         m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name,
         m.avatar, m.media_url, m.media_type, m.prompt,
         exists (select 1 from story_views v where v.story_id = m.id and v.viewer = auth.uid()),
         (select r.emoji from story_reactions r where r.story_id = m.id and r.user_id = auth.uid()),
         m.poll, m.culture
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join map_pins m on m.user_id = o.other
  left join chat_handles h on h.user_id = o.other
  left join profiles p on p.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b)
    and m.is_approved and m.avatar is not null
    and m.created_at > story_cutoff()
  order by f.id, m.created_at asc
  limit 500;
$$;

drop function if exists public.my_stories(boolean, timestamptz, integer);
create function public.my_stories(p_live_only boolean default false, p_before timestamptz default null, p_limit integer default 60)
returns table (id uuid, latitude double precision, longitude double precision, city text, emotion text, story text, language text,
               created_at timestamptz, place_name text, avatar text, media_url text, media_type text, prompt text,
               is_approved boolean, live boolean, hidden_from_profile boolean, views integer, reactions integer, top_reactions text[],
               poll jsonb, culture text)
language sql stable security definer set search_path = public as $$
  select m.id, m.latitude, m.longitude, m.city, m.emotion, m.story, m.language, m.created_at, m.place_name, m.avatar,
         m.media_url, m.media_type, m.prompt, m.is_approved, m.created_at > story_cutoff(), m.hidden_from_profile,
         (select count(*)::int from story_views v where v.story_id = m.id),
         (select count(*)::int from story_reactions r where r.story_id = m.id),
         (select array_agg(z.emoji) from (select r.emoji from story_reactions r where r.story_id = m.id
                                           group by r.emoji order by count(*) desc limit 3) z),
         m.poll, m.culture
  from map_pins m
  where auth.uid() is not null and m.user_id = auth.uid()
    and (not coalesce(p_live_only, false) or m.created_at > story_cutoff())
    and (p_before is null or m.created_at < p_before)
  order by m.created_at desc
  limit least(greatest(coalesce(p_limit, 60), 1), 200);
$$;

create or replace function public.get_story(p_id uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  m map_pins;
  fid uuid;
begin
  if me is null then raise exception 'not_signed_in'; end if;
  select * into m from map_pins where id = p_id;
  if not found then return null; end if;
  if not (m.user_id = me
          or (m.is_approved and (m.created_at > story_cutoff()
              or (m.culture is not null and m.created_at > now() - interval '30 days')
              or exists (select 1 from direct_messages dm where dm.story_id = p_id and is_my_friendship(dm.friendship_id))))) then
    return null;
  end if;
  select f.id into fid from friendships f where f.user_a = least(me, m.user_id) and f.user_b = greatest(me, m.user_id);
  return json_build_object(
    'id', m.id, 'latitude', m.latitude, 'longitude', m.longitude, 'city', m.city, 'emotion', m.emotion, 'story', m.story,
    'language', m.language, 'created_at', m.created_at, 'place_name', m.place_name, 'avatar', m.avatar,
    'media_url', m.media_url, 'media_type', m.media_type, 'prompt', m.prompt, 'poll', m.poll, 'culture', m.culture,
    'mine', m.user_id = me, 'live', m.is_approved and m.created_at > story_cutoff(),
    'seen', exists (select 1 from story_views v where v.story_id = p_id and v.viewer = me),
    'my_reaction', (select r.emoji from story_reactions r where r.story_id = p_id and r.user_id = me),
    'author', case when m.user_id <> me and m.avatar is not null and fid is not null then (
      select json_build_object('friendship_id', fid, 'handle', coalesce(h.handle, '@' || p.username, 'Friend'),
                               'username', p.username, 'avatar', p.avatar, 'photo', p.photo_url)
      from (select 1) one left join chat_handles h on h.user_id = m.user_id left join profiles p on p.user_id = m.user_id) end
  );
end $$;

-- ── Culture Bridge ────────────────────────────────────────────────────
create or replace function public.my_culture()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'country', (select country from profiles where user_id = auth.uid()),
    'open', coalesce((select culture_open from profiles where user_id = auth.uid()), false),
    'answered', coalesce((select json_agg(distinct m.culture) from map_pins m
                          where m.user_id = auth.uid() and m.culture is not null and m.created_at > now() - interval '30 days'), '[]'::json));
$$;

-- Answers to a culture question from the last 30 days, with the author's country (never their name).
create or replace function public.culture_answers(p_theme text, p_limit integer default 120)
returns table (id uuid, created_at timestamptz, story text, emotion text, prompt text, place_name text, avatar text,
               media_url text, media_type text, country text, mine boolean, poll jsonb)
language sql stable security definer set search_path = public as $$
  select m.id, m.created_at, m.story, m.emotion, m.prompt, m.place_name, m.avatar, m.media_url, m.media_type,
         p.country, m.user_id = auth.uid(), m.poll
  from map_pins m
  left join profiles p on p.user_id = m.user_id
  where auth.uid() is not null and m.culture = p_theme and m.is_approved
    and m.created_at > now() - interval '30 days'
    and not is_blocked_between(auth.uid(), m.user_id)
  order by m.created_at desc
  limit least(greatest(coalesce(p_limit, 120), 1), 300);
$$;

-- How many answers each theme got, per country (last 30 days).
create or replace function public.culture_counts()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_object_agg(t.culture, t.by_country), '{}'::json) from (
    select x.culture, json_object_agg(x.country, x.n) as by_country from (
      select m.culture, coalesce(p.country, '??') as country, count(*) as n
      from map_pins m left join profiles p on p.user_id = m.user_id
      where m.culture is not null and m.is_approved and m.created_at > now() - interval '30 days'
      group by 1, 2) x
    group by x.culture) t;
$$;

-- People from other countries who chose to be found for culture exchange.
create or replace function public.culture_people()
returns table (user_ref uuid, handle text, username text, avatar text, photo_url text, country text,
               answer text, answer_theme text, requested boolean)
language sql stable security definer set search_path = public as $$
  select p.user_id, coalesce(h.handle, '@' || p.username, 'Someone'), p.username, p.avatar, p.photo_url, p.country,
         a.story, a.culture,
         exists (select 1 from friend_requests r where r.from_user = auth.uid() and r.to_user = p.user_id)
  from profiles p
  left join chat_handles h on h.user_id = p.user_id
  left join lateral (select m.story, m.culture from map_pins m
                     where m.user_id = p.user_id and m.culture is not null and m.is_approved and m.avatar is not null
                     order by m.created_at desc limit 1) a on true
  where auth.uid() is not null
    and p.user_id <> auth.uid()
    and p.culture_open and p.country is not null
    and p.country is distinct from (select me.country from profiles me where me.user_id = auth.uid())
    and p.user_id not in (select my_friend_ids())
    and not is_blocked_between(auth.uid(), p.user_id)
    and not exists (select 1 from auth.users u where u.id = p.user_id and u.banned_until > now())
  order by (a.story is not null) desc, p.last_active_at desc nulls last
  limit 30;
$$;

alter table public.friend_requests add column if not exists note text;
alter table public.friend_requests drop constraint if exists friend_requests_note_check;
alter table public.friend_requests add constraint friend_requests_note_check check (note is null or char_length(note) between 1 and 120);

-- A friend request with a short hello ("Салом! I'm from Dushanbe…"). Only to people who are open to it.
create or replace function public.send_culture_hello(p_user_ref uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if auth.uid() is null or p_user_ref = auth.uid() then raise exception 'invalid'; end if;
  if is_banned() then raise exception 'banned'; end if;
  if not feature_on('friend_requests') then raise exception 'paused'; end if;
  if not exists (select 1 from profiles where user_id = p_user_ref and culture_open) then raise exception 'not_open'; end if;
  if v_note is not null and (char_length(v_note) > 120 or not story_text_ok(v_note)) then raise exception 'note_not_allowed'; end if;
  perform send_friend_request(p_user_ref);
  update friend_requests set note = v_note where from_user = auth.uid() and to_user = p_user_ref;
end $$;

drop function if exists public.incoming_friend_requests();
create function public.incoming_friend_requests()
returns table (request_id uuid, handle text, avatar text, home_city text, mutual text[], created_at timestamptz,
               note text, country text, username text)
language sql stable security definer set search_path = public as $$
  select r.id, coalesce(h.handle, '@' || p.username, 'Someone'), p.avatar, coalesce(p.home_city, 'other'),
         mutual_handles(r.from_user), r.created_at, r.note, p.country, p.username
  from friend_requests r
  left join chat_handles h on h.user_id = r.from_user
  left join profiles p on p.user_id = r.from_user
  where r.to_user = auth.uid()
  order by r.created_at desc;
$$;

-- ── Notes (like Instagram) ────────────────────────────────────────────
create table if not exists public.user_notes (
  user_id    uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 60),
  created_at timestamptz not null default now()
);
alter table public.user_notes enable row level security;
revoke all on public.user_notes from anon, authenticated;

create or replace function public.set_note(p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare b text := nullif(btrim(coalesce(p_body, '')), '');
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if b is null then delete from user_notes where user_id = auth.uid(); return; end if;
  if is_banned() then raise exception 'banned'; end if;
  if char_length(b) > 60 or not story_text_ok(b) then raise exception 'note_not_allowed'; end if;
  insert into user_notes (user_id, body, created_at) values (auth.uid(), b, now())
  on conflict (user_id) do update set body = excluded.body, created_at = now();
end $$;

create or replace function public.my_note()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('body', n.body, 'created_at', n.created_at)
  from user_notes n where n.user_id = auth.uid() and n.created_at > now() - interval '24 hours';
$$;

create or replace function public.friends_notes()
returns table (friendship_id uuid, body text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select f.id, n.body, n.created_at
  from friendships f
  cross join lateral (select case when f.user_a = auth.uid() then f.user_b else f.user_a end as other) o
  join user_notes n on n.user_id = o.other
  where auth.uid() in (f.user_a, f.user_b) and n.created_at > now() - interval '24 hours'
  order by n.created_at desc;
$$;

-- ── edit a message for 15 minutes ─────────────────────────────────────
alter table public.direct_messages add column if not exists edited_at timestamptz;

create or replace function public.edit_message(p_id uuid, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare b text := btrim(coalesce(p_body, ''));
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if is_banned() or not feature_on('chat') then raise exception 'not_allowed'; end if;
  if char_length(b) not between 1 and 500
     or b ~* '(\+?\d[\d\s().-]{7,}\d)|([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,})|(https?://|www\.)' then
    raise exception 'not_allowed';
  end if;
  update direct_messages set body = b, edited_at = now()
   where id = p_id and sender = auth.uid() and kind = 'text' and created_at > now() - interval '15 minutes';
  if not found then raise exception 'too_late'; end if;
end $$;

-- ── admin: culture numbers ────────────────────────────────────────────
create or replace function public.admin_overview()
returns json language plpgsql stable security definer set search_path = public, auth as $$
begin
  perform assert_admin();
  return json_build_object(
    'users',        (select count(*) from auth.users),
    'users_24h',    (select count(*) from auth.users where created_at > now() - interval '1 day'),
    'users_7d',     (select count(*) from auth.users where created_at > now() - interval '7 days'),
    'active_24h',   (select count(*) from profiles where last_active_at > now() - interval '1 day'),
    'online_now',   (select count(*) from profiles where last_active_at > now() - interval '3 minutes'),
    'banned',       (select count(*) from auth.users where banned_until > now()),
    'stories',      (select count(*) from map_pins where is_approved and created_at > story_cutoff()),
    'stories_all',  (select count(*) from map_pins),
    'stories_24h',  (select count(*) from map_pins where created_at > now() - interval '1 day'),
    'pending',      (select count(*) from map_pins where not is_approved),
    'reports_open', (select count(*) from content_reports where status = 'open'),
    'friendships',  (select count(*) from friendships),
    'messages_24h', (select count(*) from direct_messages where created_at > now() - interval '1 day'),
    'views_24h',    (select count(*) from story_views where viewed_at > now() - interval '1 day'),
    'reactions_24h',(select count(*) from story_reactions where created_at > now() - interval '1 day'),
    'culture_7d',   (select count(*) from map_pins where culture is not null and created_at > now() - interval '7 days'),
    'culture_open', (select count(*) from profiles where culture_open),
    'countries',    (select count(distinct country) from profiles where country is not null),
    'signups_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from auth.users
                             where created_at > now() - interval '14 days' group by 1) d),
    'stories_by_day', (select coalesce(json_agg(json_build_object('day', d.day, 'n', d.n) order by d.day), '[]'::json)
                       from (select created_at::date as day, count(*) as n from map_pins
                             where created_at > now() - interval '14 days' group by 1) d)
  );
end $$;

-- ── permissions for everything above ──────────────────────────────────
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated', r.sig);
  end loop;
end $$;
revoke execute on function public.admin_note(text, text, jsonb) from authenticated;
revoke execute on function public.map_pins_before_insert() from authenticated;
revoke execute on function public.guard_feature() from authenticated;
revoke execute on function public.assert_admin() from authenticated;
revoke execute on function public.hide_reported_message() from authenticated;
revoke execute on function public.is_blocked_between(uuid, uuid) from authenticated;
revoke execute on function public.mutual_handles(uuid) from authenticated;
revoke execute on function public.my_friend_ids() from authenticated;


-- ════════ 017_username_login ════════
-- ════════════════════════════════════════════════════════════════════
-- Rendez-vous · 017 · sign in with a username instead of an email
--   An account made with a username gets an internal address
--   <username>@bekabatuev-png.github.io that can't receive mail, so
--   nobody can take it over by email. The app looks the address up
--   from the username when signing in. Real emails are never exposed.
-- Non-destructive. Safe to re-run.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.login_names (
  username    text primary key check (username ~ '^[a-z0-9._]{3,20}$'),
  user_id     uuid not null unique references auth.users (id) on delete cascade,
  login_email text not null unique,
  created_at  timestamptz not null default now()
);
alter table public.login_names enable row level security;
revoke all on public.login_names from anon, authenticated;

-- Only these internal domains can be linked to a username (never a real inbox).
create or replace function public.login_domain_ok(p_email text)
returns boolean language sql immutable set search_path = public as $$
  select lower(split_part(coalesce(p_email, ''), '@', 2)) in ('bekabatuev-png.github.io');
$$;

-- Is this username free for a new account? (before signing in)
create or replace function public.login_name_free(p_username text)
returns boolean language sql stable security definer set search_path = public as $$
  select lower(trim(p_username)) ~ '^[a-z0-9._]{3,20}$'
     and lower(trim(p_username)) !~ '(^\.|\.$|\.\.)'
     and not username_reserved(lower(trim(p_username)))
     and not exists (select 1 from login_names where username = lower(trim(p_username)))
     and not exists (select 1 from profiles where lower(username) = lower(trim(p_username)));
$$;

-- Sign-in: username → the internal address of a username account (null if none).
create or replace function public.login_email(p_username text)
returns text language sql stable security definer set search_path = public as $$
  select login_email from login_names where username = lower(trim(p_username));
$$;

-- Right after creating an account with a username: link it and set @username.
create or replace function public.claim_login_name(p_username text)
returns void language plpgsql security definer set search_path = public, auth as $$
declare
  u text := lower(trim(p_username));
  e text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if not login_domain_ok(e) or split_part(e, '@', 1) <> u then raise exception 'invalid'; end if;
  if exists (select 1 from login_names where username = u and user_id <> auth.uid()) then raise exception 'username_taken'; end if;
  perform set_username(u);
  insert into login_names (username, user_id, login_email) values (u, auth.uid(), e)
  on conflict (user_id) do nothing;
end $$;

-- If a username account changes its @username, the sign-in name follows.
create or replace function public.sync_login_name()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.username is distinct from old.username and new.username is not null then
    update login_names set username = lower(new.username) where user_id = new.user_id;
  end if;
  return new;
end $$;
drop trigger if exists profiles_sync_login_name on public.profiles;
create trigger profiles_sync_login_name after update of username on public.profiles
  for each row execute function public.sync_login_name();

revoke execute on function public.login_domain_ok(text) from public, anon, authenticated;
revoke execute on function public.sync_login_name() from public, anon, authenticated;
revoke execute on function public.claim_login_name(text) from public, anon;
grant execute on function public.claim_login_name(text) to authenticated;
-- these two are needed before signing in
grant execute on function public.login_name_free(text) to anon, authenticated;
grant execute on function public.login_email(text) to anon, authenticated;


-- ── make yourself admin (run once, with your own e-mail) ───────────────
-- insert into public.admins (user_id) select id from auth.users where email = 'you@example.com';

-- refresh the API's view of the database
notify pgrst, 'reload schema';
