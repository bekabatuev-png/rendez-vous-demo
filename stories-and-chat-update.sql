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

notify pgrst, 'reload schema';
