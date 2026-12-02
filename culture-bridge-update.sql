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

notify pgrst, 'reload schema';
