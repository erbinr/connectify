-- Connectify 0008: signing in with a passkey, next to Apple and Google.
-- The phone keeps the private half; here go only the public key and the id of each passkey.
-- The Worker checks the signature and then calls these functions. Nothing existing is deleted.

alter table public.identities drop constraint identities_provider;
alter table public.identities add constraint identities_provider check (provider in ('apple', 'google', 'passkey'));

create table public.passkeys (
  -- The credential id the authenticator chose, in base64url. Also the "subject" in identities.
  credential_id text primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  -- P-256 public key, uncompressed point (65 bytes) in base64.
  public_key text not null,
  sign_count bigint not null default 0,
  device_name text,
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  constraint passkeys_credential_len check (char_length(credential_id) between 16 and 1400),
  constraint passkeys_key_len check (char_length(public_key) = 88)
);
create index passkeys_user_idx on public.passkeys (user_id);

-- A challenge is good once and for five minutes.
create table public.passkey_challenges (
  challenge text primary key,
  kind text not null,
  -- Set when someone already signed in adds a passkey to the account.
  user_id uuid references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  constraint passkey_challenges_kind check (kind in ('register', 'login'))
);
create index passkey_challenges_user_idx on public.passkey_challenges (user_id);

alter table public.passkeys enable row level security;
alter table public.passkey_challenges enable row level security;
alter table public.passkeys force row level security;
alter table public.passkey_challenges force row level security;
revoke all on public.passkeys, public.passkey_challenges from anon, authenticated;
grant all on public.passkeys, public.passkey_challenges to service_role;

-- Notes a new challenge. With a session it is for adding a passkey to that account, and
-- answers who the account is and which passkeys it already has (the phone must not make a second one).
create function public.cx_passkey_challenge(p_sid text, p_kind text, p_challenge text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles;
begin
  delete from public.passkey_challenges where created_at < now() - interval '5 minutes';
  if p_sid is not null then
    v_me := public.cx_auth(p_sid);
    if p_kind <> 'register' then perform public.cx_fail('passkey_invalid'); end if;
    if (select count(*) from public.passkeys where user_id = v_me.id) >= 10 then perform public.cx_fail('passkey_limit'); end if;
  end if;
  insert into public.passkey_challenges (challenge, kind, user_id) values (p_challenge, p_kind, v_me.id);
  return jsonb_build_object(
    'userId', v_me.id,
    'username', v_me.username,
    'displayName', v_me.display_name,
    'credentialIds', coalesce((select jsonb_agg(k.credential_id) from public.passkeys k where k.user_id = v_me.id), '[]'::jsonb)
  );
end $$;

-- Uses up a challenge. Answers the account it was made for, if any.
create function public.cx_passkey_take(p_challenge text, p_kind text) returns uuid
language plpgsql as $$
declare
  v_row public.passkey_challenges;
begin
  delete from public.passkey_challenges where challenge = p_challenge and kind = p_kind returning * into v_row;
  if not found or v_row.created_at < now() - interval '5 minutes' then perform public.cx_fail('challenge_expired'); end if;
  return v_row.user_id;
end $$;

-- The Worker verified a new passkey. With p_sid it is added to that account; without, it opens
-- a new account and its first session, like a first sign in with Apple or Google.
create function public.cx_passkey_register(
  p_sid text, p_challenge text, p_credential_id text, p_public_key text, p_sign_count bigint,
  p_token_hash text, p_device text, p_ttl_s integer
) returns jsonb
language plpgsql as $$
declare
  v_for uuid := public.cx_passkey_take(p_challenge, 'register');
  v_me public.profiles;
  v_result jsonb;
begin
  if exists (select 1 from public.passkeys where credential_id = p_credential_id) then perform public.cx_fail('passkey_invalid'); end if;
  if p_sid is not null then
    v_me := public.cx_auth(p_sid);
    if v_for is distinct from v_me.id then perform public.cx_fail('challenge_expired'); end if;
    insert into public.identities (provider, subject, user_id) values ('passkey', p_credential_id, v_me.id);
    insert into public.passkeys (credential_id, user_id, public_key, sign_count, device_name)
    values (p_credential_id, v_me.id, p_public_key, coalesce(p_sign_count, 0), left(p_device, 80));
    return jsonb_build_object('user', public.cx_self(v_me));
  end if;
  if v_for is not null then perform public.cx_fail('challenge_expired'); end if;
  v_result := public.cx_sign_in('passkey', p_credential_id, null, p_token_hash, p_device, p_ttl_s);
  insert into public.passkeys (credential_id, user_id, public_key, sign_count, device_name)
  values (p_credential_id, (v_result -> 'user' ->> 'id')::uuid, p_public_key, coalesce(p_sign_count, 0), left(p_device, 80));
  select * into v_me from public.profiles where id = (v_result -> 'user' ->> 'id')::uuid;
  return jsonb_build_object('user', public.cx_self(v_me), 'isNew', v_result -> 'isNew');
end $$;

-- What the Worker needs to check a signature.
create function public.cx_passkey_get(p_credential_id text) returns jsonb
language sql stable as $$
  select jsonb_build_object('publicKey', k.public_key, 'signCount', k.sign_count)
  from public.passkeys k where k.credential_id = p_credential_id
$$;

-- The Worker verified the signature of a known passkey: opens a session.
create function public.cx_passkey_login(
  p_challenge text, p_credential_id text, p_sign_count bigint, p_token_hash text, p_device text, p_ttl_s integer
) returns jsonb
language plpgsql as $$
declare
  v_key public.passkeys;
begin
  perform public.cx_passkey_take(p_challenge, 'login');
  select * into v_key from public.passkeys where credential_id = p_credential_id for update;
  if not found then perform public.cx_fail('passkey_invalid'); end if;
  -- A counter that goes back means a copy of the key. Passkeys kept in iCloud always say 0.
  if coalesce(p_sign_count, 0) <> 0 or v_key.sign_count <> 0 then
    if coalesce(p_sign_count, 0) <= v_key.sign_count then perform public.cx_fail('passkey_invalid'); end if;
  end if;
  update public.passkeys set sign_count = coalesce(p_sign_count, 0), last_used_at = now() where credential_id = p_credential_id;
  return public.cx_sign_in('passkey', p_credential_id, null, p_token_hash, p_device, p_ttl_s);
end $$;

create function public.cx_passkeys(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  return jsonb_build_object('passkeys', coalesce((
    select jsonb_agg(jsonb_build_object('id', k.credential_id, 'deviceName', k.device_name, 'createdAt', k.created_at, 'lastUsedAt', k.last_used_at) order by k.created_at)
    from public.passkeys k where k.user_id = v_me.id
  ), '[]'::jsonb));
end $$;

-- Takes a passkey off the account. Never the last way left to sign in.
create function public.cx_passkey_remove(p_sid text, p_credential_id text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  if not exists (select 1 from public.passkeys where credential_id = p_credential_id and user_id = v_me.id) then perform public.cx_fail('not_found'); end if;
  if (select count(*) from public.identities where user_id = v_me.id) <= 1 then perform public.cx_fail('last_sign_in'); end if;
  delete from public.passkeys where credential_id = p_credential_id and user_id = v_me.id;
  delete from public.identities where provider = 'passkey' and subject = p_credential_id and user_id = v_me.id;
  select * into v_me from public.profiles where id = v_me.id;
  return jsonb_build_object('user', public.cx_self(v_me));
end $$;

-- Only the server calls these.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'cx\_passkey%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.signature);
    execute format('grant execute on function %s to service_role', f.signature);
  end loop;
end $$;

notify pgrst, 'reload schema';
