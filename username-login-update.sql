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

notify pgrst, 'reload schema';
