-- Connectify 0002: the API, as functions.
--
-- The Worker calls one function per request (PostgREST /rpc) with the hash of the
-- caller's session, so each request is one transaction and the rules live in one
-- place. A function answers jsonb. A broken rule raises SQLSTATE CX000 with a short
-- code as its message ("not_found", "forbidden"...), which the Worker turns into
-- the HTTP answer. A few answer {"error": code} instead: the ones that must keep
-- what they wrote (a failed PIN attempt has to count).
--
-- "events" in an answer is a list of {to, event}: what the Worker pushes to each
-- account's open sockets. "push" is who gets an Apple notice.

create function public.cx_fail(p_code text) returns void
language plpgsql as $$
begin
  raise exception using errcode = 'CX000', message = p_code;
end $$;

create function public.cx_min_age() returns integer
language sql immutable as $$ select 13 $$;

-- Whole seconds of a fixed window, so a bucket is one row per window.
create function public.cx_rate_hit(p_bucket text, p_window_s integer) returns integer
language plpgsql as $$
declare
  v_start timestamptz := to_timestamp(floor(extract(epoch from now()) / p_window_s) * p_window_s);
  v_count integer;
begin
  insert into public.rate_limits (bucket, window_start, count) values (p_bucket, v_start, 1)
  on conflict (bucket, window_start) do update set count = public.rate_limits.count + 1
  returning count into v_count;
  return v_count;
end $$;

create function public.cx_rate_count(p_bucket text, p_window_s integer) returns integer
language sql stable as $$
  select coalesce((
    select count from public.rate_limits
    where bucket = p_bucket
      and window_start = to_timestamp(floor(extract(epoch from now()) / p_window_s) * p_window_s)
  ), 0)
$$;

-- Letters and digits only, lowercase, with the usual look-alikes folded, so "p.u-t4" is caught too.
create function public.cx_fold(p_text text) returns text
language sql immutable as $$
  select regexp_replace(
    translate(lower(coalesce(p_text, '')), 'áàäâãéèëêíìïîóòöôõúùüûñç013457@$', 'aaaaaeeeeiiiiooooouuuuncoieastas'),
    '[^a-z]', '', 'g')
$$;

create function public.cx_text_ok(p_text text) returns boolean
language sql stable as $$
  select not exists (
    select 1 from public.banned_terms where position(term in public.cx_fold(p_text)) > 0
  )
$$;

create function public.cx_new_pin() returns text
language plpgsql as $$
declare
  v_alphabet constant text := '0123456789AEIOU';
  v_pin text;
  v_bytes bytea;
begin
  loop
    v_bytes := decode(replace(gen_random_uuid()::text, '-', ''), 'hex');
    v_pin := '';
    -- 255 is a multiple of 15: dropping that one value keeps every character equally likely.
    for i in 0..15 loop
      if get_byte(v_bytes, i) < 255 and char_length(v_pin) < 6 then
        v_pin := v_pin || substr(v_alphabet, get_byte(v_bytes, i) % 15 + 1, 1);
      end if;
    end loop;
    exit when char_length(v_pin) = 6 and not exists (select 1 from public.profiles where pin = v_pin);
  end loop;
  return v_pin;
end $$;

-- Who is calling. Raises unless the session is live and the account active.
create function public.cx_auth(p_sid text, p_ready boolean default true) returns public.profiles
language plpgsql as $$
declare
  v_me public.profiles;
begin
  select p.* into v_me
  from public.sessions s join public.profiles p on p.id = s.user_id
  where s.token_hash = p_sid and s.expires_at > now();
  if not found then perform public.cx_fail('unauthorized'); end if;
  if v_me.status <> 'active' then perform public.cx_fail('suspended'); end if;
  if p_ready and (v_me.username is null or v_me.public_key is null) then perform public.cx_fail('onboarding_required'); end if;
  return v_me;
end $$;

create function public.cx_blocked(p_a uuid, p_b uuid) returns boolean
language sql stable as $$
  select exists (
    select 1 from public.blocks
    where (blocker_id = p_a and blocked_id = p_b) or (blocker_id = p_b and blocked_id = p_a)
  )
$$;

create function public.cx_are_friends(p_a uuid, p_b uuid) returns boolean
language sql stable as $$
  select exists (
    select 1 from public.friendships
    where user_low = least(p_a, p_b) and user_high = greatest(p_a, p_b) and status = 'accepted'
  )
$$;

-- What another account may see of someone.
create function public.cx_user(p public.profiles) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', p.id,
    'username', p.username,
    'displayName', coalesce(p.display_name, p.username),
    'bio', p.bio,
    'avatarId', p.avatar_media_id,
    'accentColor', p.accent_color,
    'publicKey', p.public_key,
    'keyVersion', p.key_version,
    'demo', p.role = 'demo',
    'lastSeenAt', case when p.show_last_seen then p.last_seen_at end
  )
$$;

-- What the account sees of itself.
create function public.cx_self(p public.profiles) returns jsonb
language sql stable as $$
  select public.cx_user(p) || jsonb_build_object(
    'birthDate', p.birth_date,
    'pin', p.pin,
    'role', p.role,
    'showLastSeen', p.show_last_seen,
    'onboarded', p.username is not null and p.public_key is not null,
    'termsAcceptedAt', p.terms_accepted_at,
    'createdAt', p.created_at,
    'providers', coalesce((select jsonb_agg(i.provider order by i.provider) from public.identities i where i.user_id = p.id), '[]'::jsonb)
  )
$$;

create function public.cx_friend_ids(p_user uuid) returns setof uuid
language sql stable as $$
  select case when user_low = p_user then user_high else user_low end
  from public.friendships
  where (user_low = p_user or user_high = p_user) and status = 'accepted'
$$;

-- One event for several accounts.
create function public.cx_fanout(p_to uuid[], p_event jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_agg(jsonb_build_object('to', t, 'event', p_event)), '[]'::jsonb)
  from unnest(p_to) as t
$$;

-- ---------------------------------------------------------------------------
-- Sessions and the account
-- ---------------------------------------------------------------------------

-- The Worker has already verified the Apple or Google token: p_subject is theirs.
create function public.cx_sign_in(
  p_provider text, p_subject text, p_email text, p_token_hash text,
  p_device text, p_ttl_s integer, p_apple_refresh text default null
) returns jsonb
language plpgsql as $$
declare
  v_user uuid;
  v_new boolean := false;
  v_me public.profiles;
begin
  select user_id into v_user from public.identities where provider = p_provider and subject = p_subject;
  if v_user is null then
    insert into public.profiles default values returning id into v_user;
    insert into public.identities (provider, subject, user_id, email, apple_refresh_token)
    values (p_provider, p_subject, v_user, p_email, p_apple_refresh);
    v_new := true;
  else
    update public.identities
    set email = coalesce(p_email, email), apple_refresh_token = coalesce(p_apple_refresh, apple_refresh_token)
    where provider = p_provider and subject = p_subject;
  end if;
  select * into v_me from public.profiles where id = v_user;
  if v_me.status <> 'active' then perform public.cx_fail('suspended'); end if;
  insert into public.sessions (token_hash, user_id, device_name, expires_at)
  values (p_token_hash, v_user, left(p_device, 80), now() + make_interval(secs => p_ttl_s));
  -- At most ten phones signed in: the oldest goes.
  delete from public.sessions where token_hash in (
    select token_hash from public.sessions where user_id = v_user order by last_used_at desc offset 10
  );
  return jsonb_build_object('user', public.cx_self(v_me), 'isNew', v_new);
end $$;

create function public.cx_me(p_sid text, p_ttl_s integer default 7776000) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
begin
  -- A session slides forward while it is used, at most one write an hour.
  update public.sessions
  set last_used_at = now(), expires_at = now() + make_interval(secs => p_ttl_s)
  where token_hash = p_sid and last_used_at < now() - interval '1 hour';
  return jsonb_build_object('user', public.cx_self(v_me));
end $$;

-- The Inbox calls this when the last socket of an account closes, and now and then while one is open.
create function public.cx_seen(p_user uuid) returns void
language sql as $$
  update public.profiles set last_seen_at = now() where id = p_user
$$;

create function public.cx_sign_out(p_sid text) returns jsonb
language plpgsql as $$
begin
  delete from public.sessions where token_hash = p_sid;
  return jsonb_build_object('ok', true);
end $$;

create function public.cx_username_free(p_sid text, p_username text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
  v_name text := lower(trim(p_username));
begin
  if v_name !~ '^[a-z0-9_]{3,20}$' then return jsonb_build_object('free', false, 'reason', 'format'); end if;
  if v_name in ('admin', 'connectify', 'soporte', 'support', 'ayuda', 'help', 'system', 'root', 'apple', 'google') or not public.cx_text_ok(v_name) then
    return jsonb_build_object('free', false, 'reason', 'not_allowed');
  end if;
  if exists (select 1 from public.profiles where username = v_name and id <> v_me.id) then
    return jsonb_build_object('free', false, 'reason', 'taken');
  end if;
  return jsonb_build_object('free', true);
end $$;

-- First run: username, birth date, key and the rules of use, all at once.
create function public.cx_onboard(
  p_sid text, p_username text, p_birth_date date, p_display_name text, p_public_key text, p_accept_terms boolean
) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
  v_name text := lower(trim(p_username));
  v_display text := nullif(trim(p_display_name), '');
  v_free jsonb;
begin
  if v_me.username is not null and v_me.public_key is not null then perform public.cx_fail('already_onboarded'); end if;
  if not coalesce(p_accept_terms, false) then perform public.cx_fail('terms_required'); end if;
  if p_birth_date is null or p_birth_date > current_date or p_birth_date < date '1900-01-01' then
    perform public.cx_fail('invalid_birth_date');
  end if;
  if age(current_date, p_birth_date) < make_interval(years => public.cx_min_age()) then perform public.cx_fail('too_young'); end if;
  v_free := public.cx_username_free(p_sid, v_name);
  if not (v_free ->> 'free')::boolean then perform public.cx_fail('username_' || (v_free ->> 'reason')); end if;
  if v_display is not null and (char_length(v_display) > 40 or not public.cx_text_ok(v_display)) then perform public.cx_fail('name_not_allowed'); end if;
  if p_public_key is null or p_public_key !~ '^[A-Za-z0-9+/]{43}=$' then perform public.cx_fail('invalid_key'); end if;
  update public.profiles
  set username = v_name, birth_date = p_birth_date, display_name = v_display, public_key = p_public_key,
      key_version = key_version + 1, terms_accepted_at = now(), pin = coalesce(pin, public.cx_new_pin())
  where id = v_me.id
  returning * into v_me;
  return jsonb_build_object('user', public.cx_self(v_me));
end $$;

-- p_patch may carry: username, displayName, bio, accentColor, showLastSeen, avatarId (null takes the photo off).
create function public.cx_update_profile(p_sid text, p_patch jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_free jsonb;
  v_text text;
  v_old_avatar uuid := v_me.avatar_media_id;
  v_paths jsonb := '[]'::jsonb;
begin
  if p_patch ? 'username' then
    v_text := lower(trim(p_patch ->> 'username'));
    if v_text is distinct from v_me.username then
      if public.cx_rate_hit('username:' || v_me.id, 86400 * 14) > 2 then perform public.cx_fail('rate_limited'); end if;
      v_free := public.cx_username_free(p_sid, v_text);
      if not (v_free ->> 'free')::boolean then perform public.cx_fail('username_' || (v_free ->> 'reason')); end if;
      v_me.username := v_text;
    end if;
  end if;
  if p_patch ? 'displayName' then
    v_text := nullif(trim(p_patch ->> 'displayName'), '');
    if v_text is not null and (char_length(v_text) > 40 or not public.cx_text_ok(v_text)) then perform public.cx_fail('name_not_allowed'); end if;
    v_me.display_name := v_text;
  end if;
  if p_patch ? 'bio' then
    v_text := nullif(trim(p_patch ->> 'bio'), '');
    if v_text is not null and (char_length(v_text) > 160 or not public.cx_text_ok(v_text)) then perform public.cx_fail('bio_not_allowed'); end if;
    v_me.bio := v_text;
  end if;
  if p_patch ? 'accentColor' then
    if (p_patch ->> 'accentColor') !~ '^#[0-9a-f]{6}$' then perform public.cx_fail('invalid_color'); end if;
    v_me.accent_color := p_patch ->> 'accentColor';
  end if;
  if p_patch ? 'showLastSeen' then v_me.show_last_seen := (p_patch ->> 'showLastSeen')::boolean; end if;
  if p_patch ? 'avatarId' then
    if p_patch ->> 'avatarId' is null then
      v_me.avatar_media_id := null;
    else
      if not exists (select 1 from public.media where id = (p_patch ->> 'avatarId')::uuid and owner_id = v_me.id and kind = 'avatar') then
        perform public.cx_fail('not_found');
      end if;
      v_me.avatar_media_id := (p_patch ->> 'avatarId')::uuid;
    end if;
  end if;
  update public.profiles
  set username = v_me.username, display_name = v_me.display_name, bio = v_me.bio, accent_color = v_me.accent_color,
      show_last_seen = v_me.show_last_seen, avatar_media_id = v_me.avatar_media_id
  where id = v_me.id
  returning * into v_me;
  -- The photo it replaces goes from the bucket too.
  if v_old_avatar is not null and v_old_avatar is distinct from v_me.avatar_media_id then
    with gone as (delete from public.media where id = v_old_avatar returning storage_path)
    select coalesce(jsonb_agg(storage_path), '[]'::jsonb) into v_paths from gone;
  end if;
  return jsonb_build_object(
    'user', public.cx_self(v_me),
    'deletePaths', v_paths,
    'events', public.cx_fanout(array(select public.cx_friend_ids(v_me.id)), jsonb_build_object('type', 'user', 'user', public.cx_user(v_me)))
  );
end $$;

-- A new phone without the old key: friends learn that the key changed.
create function public.cx_set_public_key(p_sid text, p_public_key text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if p_public_key is null or p_public_key !~ '^[A-Za-z0-9+/]{43}=$' then perform public.cx_fail('invalid_key'); end if;
  if p_public_key = v_me.public_key then return jsonb_build_object('user', public.cx_self(v_me), 'events', '[]'::jsonb); end if;
  update public.profiles set public_key = p_public_key, key_version = key_version + 1 where id = v_me.id returning * into v_me;
  -- Group keys wrapped for the old key are useless now: every group of this account needs a new one.
  delete from public.group_keys where user_id = v_me.id;
  update public.conversations set needs_rotation = true
  where kind = 'group' and id in (select conversation_id from public.conversation_members where user_id = v_me.id);
  return jsonb_build_object(
    'user', public.cx_self(v_me),
    'events', public.cx_fanout(array(select public.cx_friend_ids(v_me.id)), jsonb_build_object('type', 'user', 'user', public.cx_user(v_me)))
  );
end $$;

create function public.cx_regenerate_pin(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if public.cx_rate_hit('pin_new:' || v_me.id, 86400) > 5 then perform public.cx_fail('rate_limited'); end if;
  update public.profiles set pin = public.cx_new_pin() where id = v_me.id returning * into v_me;
  return jsonb_build_object('user', public.cx_self(v_me));
end $$;

create function public.cx_register_push(p_sid text, p_token text, p_kind text, p_sandbox boolean) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
begin
  if p_token !~ '^[0-9a-f]{32,200}$' or p_kind not in ('alert', 'voip') then perform public.cx_fail('invalid_token'); end if;
  insert into public.apns_tokens (token, user_id, session_hash, kind, sandbox)
  values (p_token, v_me.id, p_sid, p_kind, coalesce(p_sandbox, false))
  on conflict (token) do update
  set user_id = excluded.user_id, session_hash = excluded.session_hash, kind = excluded.kind, sandbox = excluded.sandbox, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

create function public.cx_unregister_push(p_sid text, p_token text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
begin
  delete from public.apns_tokens where token = p_token and user_id = v_me.id;
  return jsonb_build_object('ok', true);
end $$;

-- Apple refused the token for good: the Worker drops it.
create function public.cx_drop_push_token(p_token text) returns void
language sql as $$ delete from public.apns_tokens where token = p_token $$;

-- Everything of the account goes at once. Answers what the Worker still has to do
-- outside the database: delete the files and revoke the Apple grant.
create function public.cx_delete_account(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
  v_paths jsonb;
  v_apple jsonb;
  v_friends uuid[];
  v_groups uuid[];
  v_events jsonb;
  v_group uuid;
begin
  if v_me.role = 'demo' then perform public.cx_fail('forbidden'); end if;
  select coalesce(jsonb_agg(storage_path), '[]'::jsonb) into v_paths from public.media where owner_id = v_me.id;
  select coalesce(jsonb_agg(apple_refresh_token), '[]'::jsonb) into v_apple
  from public.identities where user_id = v_me.id and apple_refresh_token is not null;
  v_friends := array(select public.cx_friend_ids(v_me.id));
  v_groups := array(
    select m.conversation_id from public.conversation_members m join public.conversations c on c.id = m.conversation_id
    where m.user_id = v_me.id and c.kind = 'group'
  );
  -- People in a chat with this account (friends or not) see it go.
  select coalesce(jsonb_agg(jsonb_build_object('to', m.user_id, 'event', jsonb_build_object('type', 'user_gone', 'userId', v_me.id))), '[]'::jsonb)
  into v_events
  from (
    select distinct user_id from public.conversation_members
    where conversation_id in (select conversation_id from public.conversation_members where user_id = v_me.id) and user_id <> v_me.id
    union select unnest(v_friends)
  ) m;
  delete from public.profiles where id = v_me.id;
  -- A group it owned passes to whoever has been in it longest; an empty one goes; the rest need a new key.
  foreach v_group in array v_groups loop
    if not exists (select 1 from public.conversation_members where conversation_id = v_group) then
      delete from public.conversations where id = v_group;
    else
      update public.conversations set needs_rotation = true where id = v_group;
      if not exists (select 1 from public.conversation_members where conversation_id = v_group and role = 'owner') then
        update public.conversation_members set role = 'owner'
        where conversation_id = v_group and user_id = (
          select user_id from public.conversation_members where conversation_id = v_group order by joined_at, user_id limit 1
        );
      end if;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'deletePaths', v_paths, 'appleRefreshTokens', v_apple, 'events', v_events);
end $$;

-- ---------------------------------------------------------------------------
-- Friends, blocks and reports
-- ---------------------------------------------------------------------------

-- By exact username or by PIN. A wrong one, a blocked one and one that does not
-- exist all answer the same, so nobody learns which it was.
create function public.cx_friend_request(p_sid text, p_username text, p_pin text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_other public.profiles;
  v_via text;
  v_row public.friendships;
  v_low uuid;
  v_high uuid;
begin
  if (p_username is null) = (p_pin is null) then perform public.cx_fail('invalid_request'); end if;
  if public.cx_rate_count('pin_fail:' || v_me.id, 900) >= 5 then return jsonb_build_object('error', 'rate_limited'); end if;
  if public.cx_rate_count('friend_req:' || v_me.id, 86400) >= 20 then return jsonb_build_object('error', 'rate_limited'); end if;
  if p_pin is not null then
    v_via := 'pin';
    select * into v_other from public.profiles where pin = upper(trim(p_pin)) and status = 'active' and username is not null;
  else
    v_via := 'username';
    select * into v_other from public.profiles where username = lower(trim(leading '@' from trim(p_username))) and status = 'active';
  end if;
  if v_other.id is null or v_other.id = v_me.id or public.cx_blocked(v_me.id, v_other.id) then
    if v_via = 'pin' then perform public.cx_rate_hit('pin_fail:' || v_me.id, 900); end if;
    return jsonb_build_object('error', 'not_found');
  end if;
  v_low := least(v_me.id, v_other.id);
  v_high := greatest(v_me.id, v_other.id);
  select * into v_row from public.friendships where user_low = v_low and user_high = v_high;
  if v_row.status = 'accepted' then return jsonb_build_object('status', 'friends', 'user', public.cx_user(v_other), 'events', '[]'::jsonb); end if;
  if v_row.status = 'pending' and v_row.requester_id = v_other.id then
    -- They had asked first: this accepts.
    return public.cx_friend_respond(p_sid, v_other.id, true);
  end if;
  if v_row.status = 'pending' then return jsonb_build_object('status', 'sent', 'user', public.cx_user(v_other), 'events', '[]'::jsonb); end if;
  perform public.cx_rate_hit('friend_req:' || v_me.id, 86400);
  insert into public.friendships (user_low, user_high, requester_id, status, via) values (v_low, v_high, v_me.id, 'pending', v_via);
  return jsonb_build_object(
    'status', 'sent',
    'user', public.cx_user(v_other),
    'events', jsonb_build_array(jsonb_build_object('to', v_other.id, 'event', jsonb_build_object('type', 'friend_request', 'user', public.cx_user(v_me)))),
    'push', jsonb_build_array(jsonb_build_object('userId', v_other.id, 'kind', 'friend_request', 'fromId', v_me.id))
  );
end $$;

create function public.cx_friend_respond(p_sid text, p_user_id uuid, p_accept boolean) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_other public.profiles;
  v_low uuid := least(v_me.id, p_user_id);
  v_high uuid := greatest(v_me.id, p_user_id);
begin
  select * into v_other from public.profiles where id = p_user_id;
  if not exists (
    select 1 from public.friendships
    where user_low = v_low and user_high = v_high and status = 'pending' and requester_id = p_user_id
  ) then
    perform public.cx_fail('not_found');
  end if;
  if not p_accept then
    delete from public.friendships where user_low = v_low and user_high = v_high;
    return jsonb_build_object('status', 'declined', 'events', '[]'::jsonb);
  end if;
  update public.friendships set status = 'accepted', accepted_at = now() where user_low = v_low and user_high = v_high;
  return jsonb_build_object(
    'status', 'friends',
    'user', public.cx_user(v_other),
    'events', jsonb_build_array(jsonb_build_object('to', v_other.id, 'event', jsonb_build_object('type', 'friend_accepted', 'user', public.cx_user(v_me)))),
    'push', jsonb_build_array(jsonb_build_object('userId', v_other.id, 'kind', 'friend_accepted', 'fromId', v_me.id))
  );
end $$;

-- Takes a friend off, or a request back.
create function public.cx_friend_remove(p_sid text, p_user_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  delete from public.friendships where user_low = least(v_me.id, p_user_id) and user_high = greatest(v_me.id, p_user_id);
  delete from public.favorites where (user_id = v_me.id and friend_id = p_user_id) or (user_id = p_user_id and friend_id = v_me.id);
  return jsonb_build_object(
    'ok', true,
    'events', jsonb_build_array(jsonb_build_object('to', p_user_id, 'event', jsonb_build_object('type', 'friend_removed', 'userId', v_me.id)))
  );
end $$;

create function public.cx_friends(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  return jsonb_build_object(
    'friends', coalesce((
      select jsonb_agg(public.cx_user(p) || jsonb_build_object(
        'favorite', exists (select 1 from public.favorites v where v.user_id = v_me.id and v.friend_id = p.id),
        'since', f.accepted_at
      ) order by lower(coalesce(p.display_name, p.username)))
      from public.friendships f
      join public.profiles p on p.id = case when f.user_low = v_me.id then f.user_high else f.user_low end
      where (f.user_low = v_me.id or f.user_high = v_me.id) and f.status = 'accepted'
    ), '[]'::jsonb),
    'incoming', coalesce((
      select jsonb_agg(public.cx_user(p) || jsonb_build_object('requestedAt', f.created_at) order by f.created_at desc)
      from public.friendships f join public.profiles p on p.id = f.requester_id
      where (f.user_low = v_me.id or f.user_high = v_me.id) and f.status = 'pending' and f.requester_id <> v_me.id
    ), '[]'::jsonb),
    'outgoing', coalesce((
      select jsonb_agg(public.cx_user(p) || jsonb_build_object('requestedAt', f.created_at) order by f.created_at desc)
      from public.friendships f
      join public.profiles p on p.id = case when f.user_low = v_me.id then f.user_high else f.user_low end
      where (f.user_low = v_me.id or f.user_high = v_me.id) and f.status = 'pending' and f.requester_id = v_me.id
    ), '[]'::jsonb)
  );
end $$;

create function public.cx_favorite(p_sid text, p_user_id uuid, p_on boolean) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if p_on then
    if not public.cx_are_friends(v_me.id, p_user_id) then perform public.cx_fail('not_found'); end if;
    insert into public.favorites (user_id, friend_id) values (v_me.id, p_user_id) on conflict do nothing;
  else
    delete from public.favorites where user_id = v_me.id and friend_id = p_user_id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Blocking ends the friendship and any request. The other side is not told.
create function public.cx_block(p_sid text, p_user_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if p_user_id = v_me.id or not exists (select 1 from public.profiles where id = p_user_id) then perform public.cx_fail('not_found'); end if;
  insert into public.blocks (blocker_id, blocked_id) values (v_me.id, p_user_id) on conflict do nothing;
  delete from public.friendships where user_low = least(v_me.id, p_user_id) and user_high = greatest(v_me.id, p_user_id);
  delete from public.favorites where (user_id = v_me.id and friend_id = p_user_id) or (user_id = p_user_id and friend_id = v_me.id);
  return jsonb_build_object(
    'ok', true,
    'events', jsonb_build_array(jsonb_build_object('to', p_user_id, 'event', jsonb_build_object('type', 'friend_removed', 'userId', v_me.id)))
  );
end $$;

create function public.cx_unblock(p_sid text, p_user_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  delete from public.blocks where blocker_id = v_me.id and blocked_id = p_user_id;
  return jsonb_build_object('ok', true);
end $$;

create function public.cx_blocks(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  return jsonb_build_object('blocked', coalesce((
    select jsonb_agg(jsonb_build_object('id', p.id, 'username', p.username, 'displayName', coalesce(p.display_name, p.username), 'avatarId', p.avatar_media_id, 'blockedAt', b.created_at) order by b.created_at desc)
    from public.blocks b join public.profiles p on p.id = b.blocked_id
    where b.blocker_id = v_me.id
  ), '[]'::jsonb));
end $$;

-- A report of a person, a message or a group. For a message, the reporter's phone
-- sends what it decrypted (p_snapshot): the server cannot read it otherwise.
create function public.cx_report(
  p_sid text, p_target_kind text, p_target_user_id uuid, p_conversation_id uuid, p_message_id uuid,
  p_reason text, p_details text, p_snapshot jsonb
) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_target uuid := p_target_user_id;
  v_snapshot jsonb := coalesce(p_snapshot, '{}'::jsonb);
  v_id uuid;
  v_group public.conversations;
begin
  if p_target_kind not in ('user', 'message', 'group') then perform public.cx_fail('invalid_request'); end if;
  if p_reason not in ('spam', 'harassment', 'sexual', 'minor', 'violence', 'other') then perform public.cx_fail('invalid_request'); end if;
  if public.cx_rate_hit('report:' || v_me.id, 86400) > 20 then perform public.cx_fail('rate_limited'); end if;
  if p_target_kind = 'message' then
    select m.sender_id into v_target
    from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
    where m.id = p_message_id and m.conversation_id = p_conversation_id;
    if v_target is null or v_target = v_me.id then perform public.cx_fail('not_found'); end if;
  elsif p_target_kind = 'group' then
    select c.* into v_group
    from public.conversations c join public.conversation_members cm on cm.conversation_id = c.id and cm.user_id = v_me.id
    where c.id = p_conversation_id and c.kind = 'group';
    if v_group.id is null then perform public.cx_fail('not_found'); end if;
    v_target := v_group.created_by;
    v_snapshot := v_snapshot || jsonb_build_object('groupTitle', v_group.title);
  else
    if v_target is null or v_target = v_me.id or not exists (select 1 from public.profiles where id = v_target) then perform public.cx_fail('not_found'); end if;
  end if;
  -- What the reported profile looked like at that moment, in case it changes later.
  if v_target is not null then
    select v_snapshot || jsonb_build_object('profile', jsonb_build_object(
      'username', p.username, 'displayName', p.display_name, 'bio', p.bio, 'avatarId', p.avatar_media_id))
    into v_snapshot from public.profiles p where p.id = v_target;
  end if;
  insert into public.reports (reporter_id, target_user_id, target_kind, message_id, conversation_id, reason, details, snapshot)
  values (v_me.id, v_target, p_target_kind, p_message_id, p_conversation_id, p_reason, nullif(trim(p_details), ''), v_snapshot)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- ---------------------------------------------------------------------------
-- Chats
-- ---------------------------------------------------------------------------

create function public.cx_member_ids(p_conversation uuid) returns uuid[]
language sql stable as $$
  select coalesce(array_agg(user_id order by joined_at, user_id), '{}') from public.conversation_members where conversation_id = p_conversation
$$;

-- Raises unless the caller is in the chat.
create function public.cx_membership(p_user uuid, p_conversation uuid) returns public.conversation_members
language plpgsql as $$
declare
  v_row public.conversation_members;
begin
  select * into v_row from public.conversation_members where conversation_id = p_conversation and user_id = p_user;
  if not found then perform public.cx_fail('not_found'); end if;
  return v_row;
end $$;

create function public.cx_message(m public.messages) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', m.id,
    'seq', m.seq,
    'conversationId', m.conversation_id,
    'senderId', m.sender_id,
    'clientId', m.client_id,
    'ciphertext', m.ciphertext,
    'epoch', m.epoch,
    'keyVersions', m.key_versions,
    'mediaIds', m.media_ids,
    'ephemeral', m.ephemeral,
    'system', m.system,
    'expiredAt', m.expired_at,
    'unsentAt', m.unsent_at,
    'createdAt', m.created_at,
    'reactions', coalesce((
      select jsonb_agg(jsonb_build_object('userId', r.user_id, 'ciphertext', r.ciphertext, 'epoch', r.epoch, 'createdAt', r.created_at) order by r.created_at)
      from public.reactions r where r.message_id = m.id
    ), '[]'::jsonb)
  )
$$;

create function public.cx_conversation(p_conversation uuid, p_viewer uuid) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', c.id,
    'kind', c.kind,
    'title', c.title,
    'avatarEmoji', c.avatar_emoji,
    'createdBy', c.created_by,
    'epoch', c.epoch,
    'needsRotation', c.needs_rotation,
    'createdAt', c.created_at,
    'lastMessageAt', c.last_message_at,
    'mutedUntil', me.muted_until,
    'archived', me.archived,
    'clearedAt', me.cleared_at,
    'canSend', c.kind = 'group' or (
      public.cx_are_friends(c.user_low, c.user_high) and not public.cx_blocked(c.user_low, c.user_high)
    ),
    'members', (
      select jsonb_agg(public.cx_user(p) || jsonb_build_object(
        'role', m.role, 'lastReadAt', m.last_read_at, 'lastDeliveredAt', m.last_delivered_at
      ) order by (m.role = 'owner') desc, m.joined_at, p.username)
      from public.conversation_members m join public.profiles p on p.id = m.user_id
      where m.conversation_id = c.id
    ),
    'unread', (
      select count(*) from public.messages x
      where x.conversation_id = c.id and x.sender_id <> p_viewer and x.unsent_at is null
        and x.created_at > greatest(coalesce(me.last_read_at, me.joined_at), coalesce(me.cleared_at, me.joined_at))
    ),
    'lastMessage', (
      select public.cx_message(x) from public.messages x
      where x.conversation_id = c.id
        and (me.cleared_at is null or x.created_at > me.cleared_at)
        and not exists (select 1 from public.hidden_messages h where h.user_id = p_viewer and h.message_id = x.id)
      order by x.seq desc limit 1
    )
  )
  from public.conversations c
  join public.conversation_members me on me.conversation_id = c.id and me.user_id = p_viewer
  where c.id = p_conversation
$$;

-- The 1 to 1 chat with a friend, made the first time it is opened.
create function public.cx_open_direct(p_sid text, p_user_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_low uuid := least(v_me.id, p_user_id);
  v_high uuid := greatest(v_me.id, p_user_id);
  v_id uuid;
begin
  select id into v_id from public.conversations where user_low = v_low and user_high = v_high;
  if v_id is null then
    if not public.cx_are_friends(v_me.id, p_user_id) or public.cx_blocked(v_me.id, p_user_id) then perform public.cx_fail('not_found'); end if;
    insert into public.conversations (kind, user_low, user_high, created_by) values ('direct', v_low, v_high, v_me.id) returning id into v_id;
    insert into public.conversation_members (conversation_id, user_id) values (v_id, v_low), (v_id, v_high);
  end if;
  return jsonb_build_object('conversation', public.cx_conversation(v_id, v_me.id));
end $$;

-- p_keys: [{userId, wrappedKey}], the new group key wrapped for each member by the caller.
create function public.cx_store_group_keys(p_conversation uuid, p_epoch integer, p_by uuid, p_keys jsonb) returns void
language plpgsql as $$
declare
  v_members uuid[] := public.cx_member_ids(p_conversation);
  v_given uuid[];
begin
  select coalesce(array_agg((k ->> 'userId')::uuid), '{}') into v_given from jsonb_array_elements(coalesce(p_keys, '[]'::jsonb)) k;
  -- Exactly one key per member: nobody left out, nobody extra.
  if not (v_given @> v_members and v_members @> v_given) or cardinality(v_given) <> cardinality(v_members) then
    perform public.cx_fail('keys_mismatch');
  end if;
  insert into public.group_keys (conversation_id, epoch, user_id, wrapped_by, wrapped_key)
  select p_conversation, p_epoch, (k ->> 'userId')::uuid, p_by, k ->> 'wrappedKey' from jsonb_array_elements(p_keys) k;
  update public.conversations set epoch = p_epoch, needs_rotation = false where id = p_conversation;
end $$;

create function public.cx_group_event(p_conversation uuid) returns jsonb
language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object('to', m.user_id, 'event',
    jsonb_build_object('type', 'conversation', 'conversation', public.cx_conversation(p_conversation, m.user_id)))), '[]'::jsonb)
  from public.conversation_members m where m.conversation_id = p_conversation
$$;

-- The app picks the id, because the group key it sends along is sealed for that id.
create function public.cx_create_group(p_sid text, p_id uuid, p_title text, p_avatar_emoji text, p_member_ids uuid[], p_keys jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_title text := trim(p_title);
  v_ids uuid[] := array(select distinct u from unnest(coalesce(p_member_ids, '{}')) u where u <> v_me.id);
  v_id uuid := p_id;
  v_user uuid;
begin
  if v_id is null or exists (select 1 from public.conversations where id = v_id) then perform public.cx_fail('invalid_request'); end if;
  if char_length(v_title) not between 1 and 60 or not public.cx_text_ok(v_title) then perform public.cx_fail('title_not_allowed'); end if;
  if cardinality(v_ids) < 1 or cardinality(v_ids) > 49 then perform public.cx_fail('invalid_members'); end if;
  if public.cx_rate_hit('group_new:' || v_me.id, 86400) > 20 then perform public.cx_fail('rate_limited'); end if;
  foreach v_user in array v_ids loop
    if not public.cx_are_friends(v_me.id, v_user) then perform public.cx_fail('invalid_members'); end if;
  end loop;
  insert into public.conversations (id, kind, title, avatar_emoji, created_by) values (v_id, 'group', v_title, nullif(left(p_avatar_emoji, 16), ''), v_me.id);
  insert into public.conversation_members (conversation_id, user_id, role) values (v_id, v_me.id, 'owner');
  insert into public.conversation_members (conversation_id, user_id) select v_id, u from unnest(v_ids) u;
  perform public.cx_store_group_keys(v_id, 1, v_me.id, p_keys);
  return jsonb_build_object('conversation', public.cx_conversation(v_id, v_me.id), 'events', public.cx_group_event(v_id));
end $$;

create function public.cx_group_update(p_sid text, p_conversation uuid, p_title text, p_avatar_emoji text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_title text := trim(p_title);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  if not exists (select 1 from public.conversations where id = p_conversation and kind = 'group') then perform public.cx_fail('not_found'); end if;
  if char_length(v_title) not between 1 and 60 or not public.cx_text_ok(v_title) then perform public.cx_fail('title_not_allowed'); end if;
  update public.conversations set title = v_title, avatar_emoji = nullif(left(p_avatar_emoji, 16), '') where id = p_conversation;
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id), 'events', public.cx_group_event(p_conversation));
end $$;

-- Adding people always comes with a new key, so they cannot read what was said before.
create function public.cx_group_add(p_sid text, p_conversation uuid, p_user_ids uuid[], p_epoch integer, p_keys jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_group public.conversations;
  v_user uuid;
begin
  perform public.cx_membership(v_me.id, p_conversation);
  select * into v_group from public.conversations where id = p_conversation and kind = 'group' for update;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_epoch <> v_group.epoch + 1 then perform public.cx_fail('stale_epoch'); end if;
  foreach v_user in array coalesce(p_user_ids, '{}') loop
    if not public.cx_are_friends(v_me.id, v_user) then perform public.cx_fail('invalid_members'); end if;
    insert into public.conversation_members (conversation_id, user_id) values (p_conversation, v_user) on conflict do nothing;
  end loop;
  if cardinality(public.cx_member_ids(p_conversation)) > 50 then perform public.cx_fail('invalid_members'); end if;
  perform public.cx_store_group_keys(p_conversation, p_epoch, v_me.id, p_keys);
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id), 'events', public.cx_group_event(p_conversation));
end $$;

-- The owner removes someone (with a new key for the rest), or anyone leaves. Whoever
-- leaves cannot make the key for the others: the group is marked and the next
-- member to write makes it first.
create function public.cx_group_remove(p_sid text, p_conversation uuid, p_user_id uuid, p_epoch integer, p_keys jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_mine public.conversation_members := public.cx_membership(v_me.id, p_conversation);
  v_group public.conversations;
  v_events jsonb;
begin
  select * into v_group from public.conversations where id = p_conversation and kind = 'group' for update;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_user_id <> v_me.id and v_mine.role <> 'owner' then perform public.cx_fail('forbidden'); end if;
  if not exists (select 1 from public.conversation_members where conversation_id = p_conversation and user_id = p_user_id) then perform public.cx_fail('not_found'); end if;
  delete from public.conversation_members where conversation_id = p_conversation and user_id = p_user_id;
  delete from public.group_keys where conversation_id = p_conversation and user_id = p_user_id;
  v_events := jsonb_build_array(jsonb_build_object('to', p_user_id, 'event', jsonb_build_object('type', 'conversation_gone', 'conversationId', p_conversation)));
  if not exists (select 1 from public.conversation_members where conversation_id = p_conversation) then
    delete from public.conversations where id = p_conversation;
    return jsonb_build_object('ok', true, 'events', v_events);
  end if;
  if not exists (select 1 from public.conversation_members where conversation_id = p_conversation and role = 'owner') then
    update public.conversation_members set role = 'owner'
    where conversation_id = p_conversation and user_id = (
      select user_id from public.conversation_members where conversation_id = p_conversation order by joined_at, user_id limit 1
    );
  end if;
  if p_user_id = v_me.id or p_keys is null then
    update public.conversations set needs_rotation = true where id = p_conversation;
  else
    if p_epoch <> v_group.epoch + 1 then perform public.cx_fail('stale_epoch'); end if;
    perform public.cx_store_group_keys(p_conversation, p_epoch, v_me.id, p_keys);
  end if;
  return jsonb_build_object('ok', true, 'events', v_events || public.cx_group_event(p_conversation));
end $$;

create function public.cx_group_rotate(p_sid text, p_conversation uuid, p_epoch integer, p_keys jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_group public.conversations;
begin
  perform public.cx_membership(v_me.id, p_conversation);
  select * into v_group from public.conversations where id = p_conversation and kind = 'group' for update;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_epoch <> v_group.epoch + 1 then perform public.cx_fail('stale_epoch'); end if;
  perform public.cx_store_group_keys(p_conversation, p_epoch, v_me.id, p_keys);
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id), 'events', public.cx_group_event(p_conversation));
end $$;

-- Every group key this account was ever given for the chat, to read old messages too.
create function public.cx_group_keys(p_sid text, p_conversation uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  return jsonb_build_object('keys', coalesce((
    select jsonb_agg(jsonb_build_object('epoch', k.epoch, 'wrappedBy', k.wrapped_by, 'wrappedKey', k.wrapped_key) order by k.epoch)
    from public.group_keys k where k.conversation_id = p_conversation and k.user_id = v_me.id
  ), '[]'::jsonb));
end $$;

create function public.cx_conversations(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  return jsonb_build_object('conversations', coalesce((
    select jsonb_agg(x.item order by x.at desc)
    from (
      select public.cx_conversation(c.id, v_me.id) as item, coalesce(c.last_message_at, c.created_at) as at
      from public.conversation_members m join public.conversations c on c.id = m.conversation_id
      where m.user_id = v_me.id
        -- A 1 to 1 chat nobody wrote in, or one deleted for me with nothing new, stays out of the list.
        and (c.kind = 'group' or (c.last_message_at is not null and (m.cleared_at is null or c.last_message_at > m.cleared_at)))
    ) x
  ), '[]'::jsonb));
end $$;

create function public.cx_get_conversation(p_sid text, p_conversation uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id));
end $$;

-- p_patch may carry: mutedUntil (timestamp or null), archived (boolean), clear (true: empty it for me).
create function public.cx_conversation_prefs(p_sid text, p_conversation uuid, p_patch jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  update public.conversation_members
  set muted_until = case when p_patch ? 'mutedUntil' then (p_patch ->> 'mutedUntil')::timestamptz else muted_until end,
      archived = case when p_patch ? 'archived' then (p_patch ->> 'archived')::boolean else archived end,
      cleared_at = case when coalesce((p_patch ->> 'clear')::boolean, false) then now() else cleared_at end,
      last_read_at = case when coalesce((p_patch ->> 'clear')::boolean, false) then now() else last_read_at end
  where conversation_id = p_conversation and user_id = v_me.id;
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id));
end $$;

-- ---------------------------------------------------------------------------
-- Messages
-- ---------------------------------------------------------------------------

create function public.cx_send(
  p_sid text, p_conversation uuid, p_client_id uuid, p_ciphertext text, p_epoch integer,
  p_key_versions integer[], p_media_ids uuid[], p_ephemeral boolean
) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_conv public.conversations;
  v_msg public.messages;
  v_media uuid[] := coalesce(p_media_ids, '{}');
  v_members uuid[];
begin
  perform public.cx_membership(v_me.id, p_conversation);
  -- Sent twice (a retry after a lost answer): the same message comes back.
  select * into v_msg from public.messages where sender_id = v_me.id and client_id = p_client_id;
  if found then
    if v_msg.conversation_id <> p_conversation then perform public.cx_fail('invalid_request'); end if;
    return jsonb_build_object('message', public.cx_message(v_msg), 'events', '[]'::jsonb, 'push', '[]'::jsonb);
  end if;
  select * into v_conv from public.conversations where id = p_conversation;
  if v_conv.kind = 'direct' then
    if not public.cx_are_friends(v_conv.user_low, v_conv.user_high) or public.cx_blocked(v_conv.user_low, v_conv.user_high) then
      perform public.cx_fail('cannot_send');
    end if;
  else
    if v_conv.needs_rotation or p_epoch <> v_conv.epoch then perform public.cx_fail('stale_epoch'); end if;
  end if;
  if p_ciphertext is null or char_length(p_ciphertext) not between 24 and 24000 then perform public.cx_fail('invalid_request'); end if;
  if cardinality(v_media) > 10 or exists (
    select 1 from unnest(v_media) u where not exists (select 1 from public.media where id = u and owner_id = v_me.id and kind = 'blob')
  ) then
    perform public.cx_fail('invalid_media');
  end if;
  if public.cx_rate_hit('send:' || v_me.id, 60) > 120 then perform public.cx_fail('rate_limited'); end if;
  insert into public.messages (conversation_id, sender_id, client_id, ciphertext, epoch, key_versions, media_ids, ephemeral)
  values (p_conversation, v_me.id, p_client_id, p_ciphertext, case when v_conv.kind = 'group' then p_epoch else 0 end,
          coalesce(p_key_versions, '{}'), v_media, coalesce(p_ephemeral, false))
  returning * into v_msg;
  update public.conversations set last_message_at = v_msg.created_at where id = p_conversation;
  update public.conversation_members set last_read_at = v_msg.created_at, last_delivered_at = v_msg.created_at
  where conversation_id = p_conversation and user_id = v_me.id;
  v_members := public.cx_member_ids(p_conversation);
  return jsonb_build_object(
    'message', public.cx_message(v_msg),
    'events', public.cx_fanout(v_members, jsonb_build_object('type', 'message', 'message', public.cx_message(v_msg))),
    'push', coalesce((
      select jsonb_agg(jsonb_build_object('userId', m.user_id, 'kind', 'message', 'fromId', v_me.id,
        'conversationId', p_conversation, 'messageId', v_msg.id, 'group', v_conv.kind = 'group'))
      from public.conversation_members m
      where m.conversation_id = p_conversation and m.user_id <> v_me.id
        and (m.muted_until is null or m.muted_until < now())
        and not public.cx_blocked(m.user_id, v_me.id)
    ), '[]'::jsonb)
  );
end $$;

-- Newest first, p_limit at a time; p_before is the seq of the oldest one already loaded.
create function public.cx_messages(p_sid text, p_conversation uuid, p_before bigint default null, p_limit integer default 50) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_mine public.conversation_members := public.cx_membership(v_me.id, p_conversation);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_items jsonb;
begin
  select coalesce(jsonb_agg(public.cx_message(x) order by x.seq desc), '[]'::jsonb) into v_items
  from (
    select m.* from public.messages m
    where m.conversation_id = p_conversation
      and (p_before is null or m.seq < p_before)
      and (v_mine.cleared_at is null or m.created_at > v_mine.cleared_at)
      -- A group shows a new member nothing from before they joined.
      and m.created_at >= v_mine.joined_at - interval '1 second'
      and not exists (select 1 from public.hidden_messages h where h.user_id = v_me.id and h.message_id = m.id)
    order by m.seq desc limit v_limit
  ) x;
  return jsonb_build_object('messages', v_items, 'more', jsonb_array_length(v_items) = v_limit);
end $$;

-- "It reached my phone" and "I have read it", up to now.
create function public.cx_mark(p_sid text, p_conversation uuid, p_read boolean) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_mine public.conversation_members := public.cx_membership(v_me.id, p_conversation);
  v_last timestamptz;
begin
  select max(created_at) into v_last from public.messages where conversation_id = p_conversation;
  if v_last is null then return jsonb_build_object('ok', true, 'events', '[]'::jsonb); end if;
  if coalesce(v_mine.last_delivered_at, '-infinity') >= v_last and (not p_read or coalesce(v_mine.last_read_at, '-infinity') >= v_last) then
    return jsonb_build_object('ok', true, 'events', '[]'::jsonb);
  end if;
  update public.conversation_members
  set last_delivered_at = v_last, last_read_at = case when p_read then v_last else last_read_at end
  where conversation_id = p_conversation and user_id = v_me.id
  returning * into v_mine;
  return jsonb_build_object('ok', true, 'events', public.cx_fanout(public.cx_member_ids(p_conversation), jsonb_build_object(
    'type', 'receipt', 'conversationId', p_conversation, 'userId', v_me.id,
    'lastDeliveredAt', v_mine.last_delivered_at, 'lastReadAt', v_mine.last_read_at)));
end $$;

-- Files no message of anyone needs any more. Answers their paths for the Worker to delete.
create function public.cx_drop_media(p_ids uuid[]) returns jsonb
language sql as $$
  with gone as (delete from public.media where id = any (p_ids) returning storage_path)
  select coalesce(jsonb_agg(storage_path), '[]'::jsonb) from gone
$$;

create function public.cx_unsend(p_sid text, p_message_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_msg public.messages;
  v_paths jsonb;
begin
  select * into v_msg from public.messages where id = p_message_id and sender_id = v_me.id and system is null;
  if not found then perform public.cx_fail('not_found'); end if;
  if v_msg.unsent_at is not null then
    return jsonb_build_object('message', public.cx_message(v_msg), 'events', '[]'::jsonb, 'deletePaths', '[]'::jsonb);
  end if;
  v_paths := public.cx_drop_media(v_msg.media_ids);
  delete from public.reactions where message_id = v_msg.id;
  update public.messages set unsent_at = now(), ciphertext = null, media_ids = '{}' where id = v_msg.id returning * into v_msg;
  return jsonb_build_object(
    'message', public.cx_message(v_msg),
    'deletePaths', v_paths,
    'events', public.cx_fanout(public.cx_member_ids(v_msg.conversation_id), jsonb_build_object('type', 'message', 'message', public.cx_message(v_msg)))
  );
end $$;

create function public.cx_hide(p_sid text, p_message_ids uuid[]) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  insert into public.hidden_messages (user_id, message_id)
  select v_me.id, m.id
  from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
  where m.id = any (p_message_ids)
  on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

-- p_ciphertext null takes the reaction off.
create function public.cx_react(p_sid text, p_message_id uuid, p_ciphertext text, p_epoch integer) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_msg public.messages;
begin
  select m.* into v_msg
  from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
  where m.id = p_message_id and m.unsent_at is null;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_ciphertext is null then
    delete from public.reactions where message_id = p_message_id and user_id = v_me.id;
  else
    insert into public.reactions (message_id, user_id, ciphertext, epoch) values (p_message_id, v_me.id, p_ciphertext, coalesce(p_epoch, 0))
    on conflict (message_id, user_id) do update set ciphertext = excluded.ciphertext, epoch = excluded.epoch, created_at = now();
  end if;
  return jsonb_build_object(
    'message', public.cx_message(v_msg),
    'events', public.cx_fanout(public.cx_member_ids(v_msg.conversation_id), jsonb_build_object('type', 'message', 'message', public.cx_message(v_msg)))
  );
end $$;

-- A photo that goes away: whoever received it opened it, so the file is deleted.
create function public.cx_expire(p_sid text, p_message_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_msg public.messages;
  v_paths jsonb;
begin
  select m.* into v_msg
  from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
  where m.id = p_message_id and m.ephemeral and m.sender_id <> v_me.id;
  if not found then perform public.cx_fail('not_found'); end if;
  if v_msg.expired_at is not null then
    return jsonb_build_object('message', public.cx_message(v_msg), 'events', '[]'::jsonb, 'deletePaths', '[]'::jsonb);
  end if;
  v_paths := public.cx_drop_media(v_msg.media_ids);
  update public.messages set expired_at = now(), ciphertext = null, media_ids = '{}' where id = v_msg.id returning * into v_msg;
  return jsonb_build_object(
    'message', public.cx_message(v_msg),
    'deletePaths', v_paths,
    'events', public.cx_fanout(public.cx_member_ids(v_msg.conversation_id), jsonb_build_object('type', 'message', 'message', public.cx_message(v_msg)))
  );
end $$;

-- Who a "typing" notice goes to. The Worker relays it; nothing is stored.
create function public.cx_typing_targets(p_sid text, p_conversation uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  return jsonb_build_object('userId', v_me.id, 'to', (
    select coalesce(jsonb_agg(m.user_id), '[]'::jsonb) from public.conversation_members m
    where m.conversation_id = p_conversation and m.user_id <> v_me.id and not public.cx_blocked(m.user_id, v_me.id)
  ));
end $$;

-- ---------------------------------------------------------------------------
-- Files
-- ---------------------------------------------------------------------------

-- Called after the Worker has put the file in the bucket.
create function public.cx_media_create(p_sid text, p_id uuid, p_kind text, p_path text, p_size integer) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if p_kind not in ('blob', 'avatar') then perform public.cx_fail('invalid_request'); end if;
  if public.cx_rate_hit('upload:' || v_me.id, 3600) > 300 then perform public.cx_fail('rate_limited'); end if;
  insert into public.media (id, owner_id, kind, storage_path, byte_size) values (p_id, v_me.id, p_kind, p_path, p_size);
  return jsonb_build_object('id', p_id);
end $$;

-- Whether the caller may download a file: their own, an avatar, or one in a message of a chat they are in.
create function public.cx_media_access(p_sid text, p_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_media public.media;
begin
  select * into v_media from public.media where id = p_id;
  if not found then perform public.cx_fail('not_found'); end if;
  if v_media.owner_id <> v_me.id and v_media.kind <> 'avatar' and not exists (
    select 1 from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
    where m.media_ids @> array[p_id]
  ) then
    perform public.cx_fail('not_found');
  end if;
  if v_media.kind = 'avatar' and v_media.owner_id <> v_me.id and public.cx_blocked(v_me.id, v_media.owner_id) then perform public.cx_fail('not_found'); end if;
  return jsonb_build_object('path', v_media.storage_path, 'kind', v_media.kind, 'size', v_media.byte_size);
end $$;

-- ---------------------------------------------------------------------------
-- Housekeeping (cron) and notices
-- ---------------------------------------------------------------------------

-- Uploaded but never sent in a message nor used as an avatar, a day later.
create function public.cx_purge() returns jsonb
language plpgsql as $$
declare
  v_paths jsonb;
begin
  delete from public.sessions where expires_at < now();
  delete from public.rate_limits where window_start < now() - interval '15 days';
  delete from public.error_logs where created_at < now() - interval '30 days';
  with gone as (
    delete from public.media x
    where x.created_at < now() - interval '1 day'
      and not exists (select 1 from public.messages m where m.media_ids @> array[x.id])
      and not exists (select 1 from public.profiles p where p.avatar_media_id = x.id)
    returning storage_path
  )
  select coalesce(jsonb_agg(storage_path), '[]'::jsonb) into v_paths from gone;
  return jsonb_build_object('deletePaths', v_paths);
end $$;

-- The phones to notify for a "push" entry, with what the notice may say.
create function public.cx_push_targets(p_user_ids uuid[], p_from uuid) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'from', (select jsonb_build_object('id', p.id, 'username', p.username, 'displayName', coalesce(p.display_name, p.username)) from public.profiles p where p.id = p_from),
    'devices', coalesce((
      select jsonb_agg(jsonb_build_object('userId', t.user_id, 'token', t.token, 'sandbox', t.sandbox))
      from public.apns_tokens t where t.user_id = any (p_user_ids) and t.kind = 'alert'
    ), '[]'::jsonb)
  )
$$;

create function public.cx_log_error(p_point text, p_code text, p_message text, p_user uuid) returns void
language sql as $$
  insert into public.error_logs (point, code, message, user_id) values (left(p_point, 120), left(p_code, 60), left(p_message, 2000), p_user)
$$;

-- Only the server calls these.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'cx\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.signature);
    execute format('grant execute on function %s to service_role', f.signature);
  end loop;
end $$;

notify pgrst, 'reload schema';
