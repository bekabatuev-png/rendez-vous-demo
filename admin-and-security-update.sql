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

-- ── make yourself admin (run once, with your own e-mail) ───────────────
-- insert into public.admins (user_id) select id from auth.users where email = 'you@example.com';

-- refresh the API's view of the database
notify pgrst, 'reload schema';
