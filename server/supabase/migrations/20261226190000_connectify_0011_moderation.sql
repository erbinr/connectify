-- Connectify 0011: reported accounts, reported files and new accounts per network.
--
-- * Deleting an account that was reported or suspended leaves a mark, so that the same
--   sign-in cannot open a new one. The mark holds keyed hashes ("prints") made by the
--   Worker, never the email or the id themselves.
-- * A suspended account can still delete itself.
-- * A reported photo or voice note can go with the report, if the reporter agrees.
-- * New accounts are limited per network, also by a print.
--
-- Independent of 0010. Nothing existing is deleted.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table public.account_marks (
  id uuid primary key default gen_random_uuid(),
  -- false: only open reports, until someone looks at them. true: a report upheld, or a suspension.
  confirmed boolean not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create index account_marks_expires_idx on public.account_marks (expires_at);

create table public.account_mark_prints (
  mark_id uuid not null references public.account_marks (id) on delete cascade,
  print text not null,
  primary key (mark_id, print),
  constraint account_mark_prints_format check (print ~ '^[0-9a-f]{64}$')
);
create index account_mark_prints_print_idx on public.account_mark_prints (print);

-- Which reports a mark rests on: dismissing them all lifts it.
create table public.account_mark_reports (
  mark_id uuid not null references public.account_marks (id) on delete cascade,
  report_id uuid not null references public.reports (id) on delete cascade,
  primary key (mark_id, report_id)
);
create index account_mark_reports_report_idx on public.account_mark_reports (report_id);

-- Copies of the files of a reported message, sent by the reporter. Readable, unlike everything else in the bucket.
create table public.report_media (
  id uuid primary key,
  -- No cascade: the row goes only once its file is gone.
  report_id uuid not null references public.reports (id),
  storage_path text not null unique,
  content_type text not null,
  byte_size integer not null,
  created_at timestamptz not null default now(),
  constraint report_media_type check (content_type in ('image/jpeg', 'audio/mp4'))
);
create index report_media_report_idx on public.report_media (report_id);

create index if not exists identities_email_idx on public.identities (email) where email is not null;

alter table public.account_marks enable row level security;
alter table public.account_mark_prints enable row level security;
alter table public.account_mark_reports enable row level security;
alter table public.report_media enable row level security;
alter table public.account_marks force row level security;
alter table public.account_mark_prints force row level security;
alter table public.account_mark_reports force row level security;
alter table public.report_media force row level security;
revoke all on public.account_marks, public.account_mark_prints, public.account_mark_reports, public.report_media from anon, authenticated;
grant all on public.account_marks, public.account_mark_prints, public.account_mark_reports, public.report_media to service_role;

-- ---------------------------------------------------------------------------
-- Signing in
-- ---------------------------------------------------------------------------

-- As in 0002, but a suspended account gets a session of one hour that is only good for
-- deleting the account or signing out: cx_auth refuses it everywhere else.
create or replace function public.cx_sign_in(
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
  insert into public.sessions (token_hash, user_id, device_name, expires_at)
  values (p_token_hash, v_user, left(p_device, 80), now() + make_interval(secs => case when v_me.status = 'active' then p_ttl_s else least(p_ttl_s, 3600) end));
  -- At most ten phones signed in: the oldest goes.
  delete from public.sessions where token_hash in (
    select token_hash from public.sessions where user_id = v_user order by last_used_at desc offset 10
  );
  if v_me.status <> 'active' then return jsonb_build_object('suspended', true); end if;
  return jsonb_build_object('user', public.cx_self(v_me), 'isNew', v_new);
end $$;

-- Whether a new account may be opened with this sign-in, from this network.
create function public.cx_signup_gate(p_prints text[], p_email text, p_from text) returns void
language plpgsql as $$
begin
  if exists (
    select 1 from public.account_mark_prints p join public.account_marks m on m.id = p.mark_id
    where p.print = any (p_prints) and m.expires_at > now()
  ) or (p_email is not null and exists (
    -- A suspended account that is still there: the same email by another way in.
    select 1 from public.identities i join public.profiles p on p.id = i.user_id
    where i.email = p_email and p.status = 'suspended'
  )) then
    perform public.cx_fail('signup_blocked');
  end if;
  if p_from is not null and public.cx_rate_hit('signup:' || p_from, 86400) > 10 then perform public.cx_fail('signup_limit'); end if;
end $$;

-- Apple and Google. p_prints: the prints of this sign-in; p_from: that of the network, if known.
create function public.cx_enter(
  p_provider text, p_subject text, p_email text, p_token_hash text, p_device text, p_ttl_s integer,
  p_apple_refresh text, p_prints text[], p_from text
) returns jsonb
language plpgsql as $$
begin
  if not exists (select 1 from public.identities where provider = p_provider and subject = p_subject) then
    perform public.cx_signup_gate(p_prints, p_email, p_from);
  end if;
  return public.cx_sign_in(p_provider, p_subject, p_email, p_token_hash, p_device, p_ttl_s, p_apple_refresh);
end $$;

-- A new account with a passkey.
create function public.cx_passkey_enter(
  p_challenge text, p_credential_id text, p_public_key text, p_sign_count bigint,
  p_token_hash text, p_device text, p_ttl_s integer, p_prints text[], p_from text
) returns jsonb
language plpgsql as $$
begin
  perform public.cx_signup_gate(p_prints, null, p_from);
  return public.cx_passkey_register(null, p_challenge, p_credential_id, p_public_key, p_sign_count, p_token_hash, p_device, p_ttl_s);
end $$;

-- Anyone can ask for a passkey challenge without an account: a ceiling per network.
create function public.cx_challenge_gate(p_from text) returns jsonb
language plpgsql as $$
begin
  if public.cx_rate_hit('challenge:' || p_from, 3600) > 100 then perform public.cx_fail('rate_limited'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------------
-- Deleting the account
-- ---------------------------------------------------------------------------

-- Like cx_auth, but a suspended account passes.
create function public.cx_auth_any(p_sid text) returns public.profiles
language plpgsql as $$
declare
  v_me public.profiles;
begin
  select p.* into v_me
  from public.sessions s join public.profiles p on p.id = s.user_id
  where s.token_hash = p_sid and s.expires_at > now()
  for update of p;
  if not found then perform public.cx_fail('unauthorized'); end if;
  return v_me;
end $$;

-- What the Worker needs to make the prints. Never leaves the Worker.
create function public.cx_close_prepare(p_sid text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth_any(p_sid);
begin
  return jsonb_build_object('userId', v_me.id, 'identities', coalesce((
    select jsonb_agg(jsonb_build_object('provider', i.provider, 'subject', i.subject, 'email', i.email))
    from public.identities i where i.user_id = v_me.id
  ), '[]'::jsonb));
end $$;

-- Deletes the account and, if it was reported or suspended, leaves the mark, all in one step.
-- p_identities: how many ways in the prints were made from, in case one was added in between.
create function public.cx_close_account(p_sid text, p_prints text[], p_identities integer) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth_any(p_sid);
  v_suspended boolean := v_me.status <> 'active';
  v_open boolean;
  v_upheld timestamptz;
  v_mark uuid;
begin
  if (select count(*) from public.identities where user_id = v_me.id) <> p_identities then perform public.cx_fail('account_changed'); end if;
  select coalesce(bool_or(status = 'open'), false), max(resolved_at) filter (where status = 'actioned')
  into v_open, v_upheld
  from public.reports where target_user_id = v_me.id;
  if v_upheld < now() - interval '12 months' then v_upheld := null; end if;
  if v_suspended or v_open or v_upheld is not null then
    insert into public.account_marks (confirmed, expires_at)
    values (v_suspended or v_upheld is not null, case
      when v_suspended then now() + interval '12 months'
      when v_upheld is not null then greatest(v_upheld + interval '12 months', case when v_open then now() + interval '30 days' end)
      else now() + interval '30 days' end)
    returning id into v_mark;
    insert into public.account_mark_prints (mark_id, print) select v_mark, x from unnest(p_prints) x on conflict do nothing;
    insert into public.account_mark_reports (mark_id, report_id)
    select v_mark, r.id from public.reports r
    where r.target_user_id = v_me.id and (r.status = 'open' or (r.status = 'actioned' and (v_suspended or r.resolved_at > now() - interval '12 months')));
  end if;
  -- cx_delete_account only takes active accounts. Nobody else sees this: the row is gone before the commit.
  if v_suspended then update public.profiles set status = 'active' where id = v_me.id; end if;
  return public.cx_delete_account(p_sid);
end $$;

-- ---------------------------------------------------------------------------
-- Reports
-- ---------------------------------------------------------------------------

-- As in 0002, but a message of a 1 to 1 chat need not be on the server: it may only exist on the phones.
create or replace function public.cx_report(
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
    if not found then
      -- Messages of a 1 to 1 chat live only on the phones (0010): the other person is who is reported.
      select other.user_id into v_target
      from public.conversations c
      join public.conversation_members mine on mine.conversation_id = c.id and mine.user_id = v_me.id
      join public.conversation_members other on other.conversation_id = c.id and other.user_id <> v_me.id
      where c.id = p_conversation_id and c.kind = 'direct' and p_message_id is not null
        and not exists (select 1 from public.messages m where m.id = p_message_id);
    end if;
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

-- Notes a file that goes with a report just made, before the Worker stores it, so that none is left untracked.
create function public.cx_report_attach(p_sid text, p_report_id uuid, p_id uuid, p_path text, p_type text, p_size integer) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_report public.reports;
begin
  select * into v_report from public.reports where id = p_report_id and reporter_id = v_me.id for update;
  if not found or v_report.target_kind <> 'message' or v_report.status <> 'open' or v_report.created_at < now() - interval '1 hour' then
    perform public.cx_fail('not_found');
  end if;
  -- A copy of such an image must not exist on the server.
  if v_report.reason = 'minor' then perform public.cx_fail('forbidden'); end if;
  if (select count(*) from public.report_media where report_id = p_report_id) >= 10 then perform public.cx_fail('rate_limited'); end if;
  insert into public.report_media (id, report_id, storage_path, content_type, byte_size) values (p_id, p_report_id, p_path, p_type, p_size);
  return jsonb_build_object('ok', true);
end $$;

-- What moderation decides. No route of the API calls it: for now it is run by hand (docs/moderacion.md).
-- p_outcome: 'actioned' or 'dismissed'. Calling it again with the other one changes the decision.
create function public.cx_resolve_report(p_report_id uuid, p_outcome text, p_suspend boolean default false, p_note text default null) returns jsonb
language plpgsql as $$
declare
  v_report public.reports;
  v_mark record;
begin
  if p_outcome not in ('actioned', 'dismissed') or (p_suspend and p_outcome <> 'actioned') then perform public.cx_fail('invalid_request'); end if;
  -- The account first, then the report: the same order as deleting an account.
  perform 1 from public.profiles where id = (select target_user_id from public.reports where id = p_report_id) for update;
  update public.reports set status = p_outcome, resolved_at = now() where id = p_report_id returning * into v_report;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_suspend and v_report.target_user_id is not null then
    update public.profiles set status = 'suspended', suspended_reason = p_note where id = v_report.target_user_id;
    delete from public.apns_tokens where user_id = v_report.target_user_id;
  end if;
  insert into public.admin_actions (action, target_user_id, report_id, note)
  values (case when p_suspend then 'suspend' else p_outcome end, v_report.target_user_id, p_report_id, p_note);
  -- If the account is already gone, its mark follows the decision.
  for v_mark in select mark_id from public.account_mark_reports where report_id = p_report_id loop
    if p_outcome = 'actioned' then
      update public.account_marks set confirmed = true, expires_at = greatest(expires_at, now() + interval '12 months') where id = v_mark.mark_id;
    elsif not exists (
      select 1 from public.account_mark_reports l join public.reports r on r.id = l.report_id
      where l.mark_id = v_mark.mark_id and r.status in ('open', 'actioned')
    ) then
      delete from public.account_marks where id = v_mark.mark_id;
    elsif not exists (
      select 1 from public.account_mark_reports l join public.reports r on r.id = l.report_id
      where l.mark_id = v_mark.mark_id and r.status = 'actioned'
    ) then
      -- What confirmed it was taken back and only open reports are left: provisional again.
      update public.account_marks set confirmed = false, expires_at = least(expires_at, now() + interval '30 days') where id = v_mark.mark_id;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'accountGone', v_report.target_user_id is null);
end $$;

-- Once a day: marks that lapsed, counters per network, and what was reported 30 days after the decision.
-- Answers the files to delete. Their rows go with cx_report_media_gone, once the files are.
create function public.cx_purge_moderation() returns jsonb
language plpgsql as $$
begin
  delete from public.account_marks where expires_at < now();
  delete from public.rate_limits where (bucket like 'signup:%' or bucket like 'challenge:%') and window_start < now() - interval '1 day';
  update public.reports set snapshot = null
  where snapshot is not null and status <> 'open' and resolved_at < now() - interval '30 days';
  return jsonb_build_object('files', coalesce((
    select jsonb_agg(jsonb_build_object('id', f.id, 'path', f.storage_path)) from (
      select x.id, x.storage_path from public.report_media x join public.reports r on r.id = x.report_id
      where r.status <> 'open' and r.resolved_at < now() - interval '30 days'
      order by x.created_at limit 500
    ) f
  ), '[]'::jsonb));
end $$;

create function public.cx_report_media_gone(p_ids uuid[]) returns void
language sql as $$
  delete from public.report_media where id = any (p_ids)
$$;

-- Only the server calls these.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in (
      'cx_sign_in', 'cx_signup_gate', 'cx_enter', 'cx_passkey_enter', 'cx_challenge_gate', 'cx_auth_any', 'cx_close_prepare',
      'cx_close_account', 'cx_report', 'cx_report_attach', 'cx_resolve_report', 'cx_purge_moderation', 'cx_report_media_gone')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.signature);
    execute format('grant execute on function %s to service_role', f.signature);
  end loop;
end $$;

notify pgrst, 'reload schema';
