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
