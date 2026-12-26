-- Connectify 0010: a 1 to 1 chat lives on the phones. The server keeps only what is still on its way.
-- 1. A device is a phone, a tablet or a browser of an account. It outlives its sessions.
-- 2. The queue holds, per device, what that device has not confirmed yet: a message, an edit,
--    a delete, a reaction. Confirmed, it is gone from the server, and so is its file once no
--    device waits for it. What nobody collects goes after 30 days.
-- 3. A 1 to 1 message is never written to public.messages. Groups keep working as before.
-- 4. The 1 to 1 messages stored so far are deleted: the phones are their home now.
-- No table, column or function is dropped.

create table public.devices (
  user_id uuid not null references public.profiles (id) on delete cascade,
  -- Made by the app on first launch and kept in its keychain.
  id uuid not null,
  name text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  primary key (user_id, id)
);

-- Which device a session belongs to. No foreign key: a device unseen for a month goes, and the
-- session that comes back registers it again.
alter table public.sessions add column device_id uuid;

create table public.queue (
  -- The order in which a device receives its items.
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  -- Null while the account has no device: the first one to register takes it.
  device_id uuid,
  -- The same on every device the item goes to. For a message, the id of the message.
  item_id uuid not null,
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  kind text not null,
  -- The message this is, or acts on. Null when it acts on the whole chat.
  message_id uuid,
  -- Whoever sent it. When that account is deleted, what it had on its way goes with it.
  sender_id uuid not null references public.profiles (id) on delete cascade,
  -- What the device receives. Content inside is encrypted end to end.
  body jsonb not null,
  media_ids uuid[] not null default '{}',
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days',
  constraint queue_device_fk foreign key (user_id, device_id) references public.devices (user_id, id) on delete cascade,
  constraint queue_kind check (kind in ('message', 'edit', 'delete', 'reaction', 'hide', 'clear', 'expire')),
  constraint queue_body_size check (pg_column_size(body) <= 65536)
);
create unique index queue_item_idx on public.queue (user_id, device_id, item_id);
create index queue_device_idx on public.queue (user_id, device_id, id);
create index queue_message_idx on public.queue (message_id);
create index queue_media_idx on public.queue using gin (media_ids);
create index queue_expires_idx on public.queue (expires_at);
create index queue_sender_idx on public.queue (sender_id);
create index queue_conversation_idx on public.queue (conversation_id);

-- What the server remembers of something sent in a 1 to 1 chat once it is delivered: that it
-- existed, who sent it and when. No content, no recipient. It makes a retry harmless and lets
-- the server check that only the author edits or deletes, and until when.
create table public.sent (
  sender_id uuid not null references public.profiles (id) on delete cascade,
  client_id uuid not null,
  item_id uuid not null,
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  kind text not null,
  seq bigint,
  created_at timestamptz not null default now(),
  primary key (sender_id, client_id)
);
create index sent_item_idx on public.sent (item_id);
create index sent_created_idx on public.sent (created_at);
create index sent_conversation_idx on public.sent (conversation_id);

-- Row level security with no policy, as on every other table: only the server reaches them.
do $$
declare t text;
begin
  foreach t in array array['devices', 'queue', 'sent'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;
grant usage, select on all sequences in schema public to service_role;

-- The 1 to 1 messages kept until now. Their files go with the next daily cleanup.
delete from public.messages m using public.conversations c where c.id = m.conversation_id and c.kind = 'direct';

-- ---------------------------------------------------------------------------
-- Devices
-- ---------------------------------------------------------------------------

-- The app calls this after signing in and on every launch.
create function public.cx_device(p_sid text, p_device uuid, p_name text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
begin
  if p_device is null then perform public.cx_fail('invalid_request'); end if;
  -- A new device pushes the oldest one out once there are ten: not something to do many times a day.
  if not exists (select 1 from public.devices where user_id = v_me.id and id = p_device)
     and public.cx_rate_hit('device:' || v_me.id, 86400) > 20 then
    perform public.cx_fail('rate_limited');
  end if;
  insert into public.devices (user_id, id, name) values (v_me.id, p_device, nullif(left(trim(coalesce(p_name, '')), 80), ''))
  on conflict (user_id, id) do update set last_seen_at = now(), name = coalesce(excluded.name, public.devices.name);
  update public.sessions set device_id = p_device where token_hash = p_sid;
  -- What arrived while the account had no device is for the first one that shows up.
  update public.queue set device_id = p_device where user_id = v_me.id and device_id is null;
  -- At most ten devices: the one unseen for longest goes, with what it had pending.
  delete from public.devices where user_id = v_me.id and id in (
    select id from public.devices where user_id = v_me.id order by (id = p_device) desc, last_seen_at desc offset 10
  );
  return jsonb_build_object('ok', true);
end $$;

-- The device of the session. Raises when the app has not registered one.
create function public.cx_device_of(p_sid text, p_user uuid) returns uuid
language plpgsql as $$
declare
  v_device uuid;
begin
  select d.id into v_device
  from public.sessions s join public.devices d on d.user_id = s.user_id and d.id = s.device_id
  where s.token_hash = p_sid and s.user_id = p_user;
  if v_device is null then perform public.cx_fail('device_required'); end if;
  return v_device;
end $$;

-- ---------------------------------------------------------------------------
-- The queue
-- ---------------------------------------------------------------------------

-- An item as a device receives it.
create function public.cx_item(p_item uuid, p_kind text, p_conversation uuid, p_message uuid, p_sender uuid, p_at timestamptz, p_body jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object('id', p_item, 'kind', p_kind, 'conversationId', p_conversation, 'messageId', p_message, 'senderId', p_sender, 'at', p_at) || p_body
$$;

-- Leaves an item for every device of p_to except the one that sent it. Answers the item.
-- A device unseen for 30 days gets nothing new: its files would wait on the server for a phone
-- that may never come back. If none of a person's devices has been seen in that time, the item
-- waits with no device, for the first one that shows up.
create function public.cx_enqueue(
  p_to uuid[], p_item uuid, p_kind text, p_conversation uuid, p_message uuid, p_sender uuid, p_skip_device uuid, p_body jsonb, p_media uuid[] default '{}'
) returns jsonb
language plpgsql as $$
declare
  v_item jsonb := public.cx_item(p_item, p_kind, p_conversation, p_message, p_sender, now(), p_body);
begin
  insert into public.queue (user_id, device_id, item_id, conversation_id, kind, message_id, sender_id, body, media_ids)
  select u.id, d.id, p_item, p_conversation, p_kind, p_message, p_sender, v_item, coalesce(p_media, '{}')
  from unnest(p_to) as u(id)
  left join public.devices d on d.user_id = u.id and (d.last_seen_at > now() - interval '30 days' or d.id = p_skip_device)
  where not (u.id = p_sender and d.id is not distinct from p_skip_device)
  on conflict (user_id, device_id, item_id) do nothing;
  return v_item;
end $$;

-- Files of 1 to 1 messages that no device waits for any more. Answers their paths for the Worker to delete.
create function public.cx_drop_unqueued(p_ids uuid[]) returns jsonb
language sql as $$
  with gone as (
    delete from public.media x
    where x.id = any (p_ids) and x.kind = 'blob'
      and not exists (select 1 from public.queue q where q.media_ids @> array[x.id])
      and not exists (select 1 from public.messages m where m.media_ids @> array[x.id])
    returning storage_path
  )
  select coalesce(jsonb_agg(storage_path), '[]'::jsonb) from gone
$$;

-- What this device has pending, oldest first. The device stores each item and then confirms it.
create function public.cx_queue(p_sid text, p_after bigint default 0, p_limit integer default 200) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_device uuid := public.cx_device_of(p_sid, v_me.id);
  v_limit integer := least(greatest(coalesce(p_limit, 200), 1), 500);
  v_items jsonb;
  v_last bigint;
  v_count integer;
begin
  update public.devices set last_seen_at = now() where user_id = v_me.id and id = v_device and last_seen_at < now() - interval '1 hour';
  select coalesce(jsonb_agg(x.body order by x.id), '[]'::jsonb), max(x.id), count(*) into v_items, v_last, v_count
  from (
    select q.id, q.body from public.queue q
    where q.user_id = v_me.id and q.device_id = v_device and q.id > coalesce(p_after, 0) and q.expires_at > now()
    order by q.id limit v_limit
  ) x;
  return jsonb_build_object('items', v_items, 'after', coalesce(v_last, coalesce(p_after, 0)), 'more', v_count = v_limit);
end $$;

-- "This device has it on disk." The items go, and so do the files nobody else waits for.
create function public.cx_ack(p_sid text, p_ids uuid[]) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_device uuid := public.cx_device_of(p_sid, v_me.id);
  v_media uuid[];
begin
  with gone as (
    delete from public.queue where user_id = v_me.id and device_id = v_device and item_id = any (p_ids) returning media_ids
  )
  select coalesce(array_agg(distinct m), '{}') into v_media from gone, unnest(gone.media_ids) as m;
  return jsonb_build_object('ok', true, 'deletePaths', public.cx_drop_unqueued(v_media));
end $$;

-- ---------------------------------------------------------------------------
-- Sending
-- ---------------------------------------------------------------------------

-- A 1 to 1 message goes to the queue of each device and is not stored. A group message is stored, as before.
create or replace function public.cx_send(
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
  v_device uuid;
  v_sent public.sent;
  v_id uuid;
  v_seq bigint;
  v_at timestamptz := now();
  v_message jsonb;
  v_item jsonb;
begin
  perform public.cx_membership(v_me.id, p_conversation);
  select * into v_conv from public.conversations where id = p_conversation;
  if p_ciphertext is null or char_length(p_ciphertext) not between 24 and 24000 then perform public.cx_fail('invalid_request'); end if;

  if v_conv.kind = 'direct' then
    v_device := public.cx_device_of(p_sid, v_me.id);
    -- Sent twice (a retry after a lost answer): the same message comes back and nothing is queued again.
    select * into v_sent from public.sent where sender_id = v_me.id and client_id = p_client_id;
    if found then
      if v_sent.conversation_id <> p_conversation or v_sent.kind <> 'message' then perform public.cx_fail('invalid_request'); end if;
      v_id := v_sent.item_id;
      v_seq := v_sent.seq;
      v_at := v_sent.created_at;
    else
      if not public.cx_are_friends(v_conv.user_low, v_conv.user_high) or public.cx_blocked(v_conv.user_low, v_conv.user_high) then
        perform public.cx_fail('cannot_send');
      end if;
      if cardinality(v_media) > 10 or exists (
        select 1 from unnest(v_media) u where not exists (select 1 from public.media where id = u and owner_id = v_me.id and kind = 'blob')
      ) then
        perform public.cx_fail('invalid_media');
      end if;
      if public.cx_rate_hit('send:' || v_me.id, 60) > 120 then perform public.cx_fail('rate_limited'); end if;
      v_id := gen_random_uuid();
      v_seq := nextval(pg_get_serial_sequence('public.messages', 'seq'));
    end if;
    v_message := jsonb_build_object(
      'id', v_id, 'seq', v_seq, 'conversationId', p_conversation, 'senderId', v_me.id, 'clientId', p_client_id,
      'ciphertext', p_ciphertext, 'epoch', 0, 'keyVersions', to_jsonb(coalesce(p_key_versions, '{}')), 'mediaIds', to_jsonb(v_media),
      'ephemeral', coalesce(p_ephemeral, false), 'system', null, 'expiredAt', null, 'unsentAt', null, 'createdAt', v_at,
      'reactions', '[]'::jsonb
    );
    if v_sent.item_id is not null then
      return jsonb_build_object('message', v_message, 'events', '[]'::jsonb, 'push', '[]'::jsonb);
    end if;
    insert into public.sent (sender_id, client_id, item_id, conversation_id, kind, seq, created_at)
    values (v_me.id, p_client_id, v_id, p_conversation, 'message', v_seq, v_at);
    v_members := public.cx_member_ids(p_conversation);
    v_item := public.cx_enqueue(v_members, v_id, 'message', p_conversation, v_id, v_me.id, v_device, jsonb_build_object('message', v_message), v_media);
    update public.conversations set last_message_at = v_at where id = p_conversation;
    update public.conversation_members set last_read_at = v_at, last_delivered_at = v_at
    where conversation_id = p_conversation and user_id = v_me.id;
    return jsonb_build_object(
      'message', v_message,
      'events', public.cx_fanout(v_members, jsonb_build_object('type', 'item', 'item', v_item)),
      'push', coalesce((
        select jsonb_agg(jsonb_build_object('userId', m.user_id, 'kind', 'message', 'fromId', v_me.id,
          'conversationId', p_conversation, 'messageId', v_id, 'group', false))
        from public.conversation_members m
        where m.conversation_id = p_conversation and m.user_id <> v_me.id
          and (m.muted_until is null or m.muted_until < now())
          and not public.cx_blocked(m.user_id, v_me.id)
      ), '[]'::jsonb)
    );
  end if;

  select * into v_msg from public.messages where sender_id = v_me.id and client_id = p_client_id;
  if found then
    if v_msg.conversation_id <> p_conversation then perform public.cx_fail('invalid_request'); end if;
    return jsonb_build_object('message', public.cx_message(v_msg), 'events', '[]'::jsonb, 'push', '[]'::jsonb);
  end if;
  if v_conv.needs_rotation or p_epoch <> v_conv.epoch then perform public.cx_fail('stale_epoch'); end if;
  if cardinality(v_media) > 10 or exists (
    select 1 from unnest(v_media) u where not exists (select 1 from public.media where id = u and owner_id = v_me.id and kind = 'blob')
  ) then
    perform public.cx_fail('invalid_media');
  end if;
  if public.cx_rate_hit('send:' || v_me.id, 60) > 120 then perform public.cx_fail('rate_limited'); end if;
  insert into public.messages (conversation_id, sender_id, client_id, ciphertext, epoch, key_versions, media_ids, ephemeral)
  values (p_conversation, v_me.id, p_client_id, p_ciphertext, p_epoch, coalesce(p_key_versions, '{}'), v_media, coalesce(p_ephemeral, false))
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
        'conversationId', p_conversation, 'messageId', v_msg.id, 'group', true))
      from public.conversation_members m
      where m.conversation_id = p_conversation and m.user_id <> v_me.id
        and (m.muted_until is null or m.muted_until < now())
        and not public.cx_blocked(m.user_id, v_me.id)
    ), '[]'::jsonb)
  );
end $$;

-- What can be done to a message of a 1 to 1 chat. Each travels through the queue until it takes effect.
--   edit      new text, sealed by the author. Only the author, within 15 minutes of sending.
--   delete    "delete for both", sealed by the author. A copy still on its way never arrives.
--   reaction  put, changed or (p_ciphertext null) taken off.
--   hide      "delete for me": only the other devices of whoever does it hear about it.
--   expire    a photo that goes away was opened by whoever received it.
-- The server cannot read any of it. The phones check the seal and who the author is.
create function public.cx_act(
  p_sid text, p_conversation uuid, p_kind text, p_client_id uuid, p_message_ids uuid[],
  p_ciphertext text default null, p_key_versions integer[] default '{}'
) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_device uuid := public.cx_device_of(p_sid, v_me.id);
  v_conv public.conversations;
  v_members uuid[];
  v_to uuid[];
  v_message uuid := p_message_ids[1];
  v_origin public.sent;
  v_media uuid[] := '{}';
  v_body jsonb;
  v_item jsonb;
  v_can_send boolean;
begin
  perform public.cx_membership(v_me.id, p_conversation);
  select * into v_conv from public.conversations where id = p_conversation;
  if v_conv.kind <> 'direct' then perform public.cx_fail('invalid_request'); end if;
  if p_kind not in ('edit', 'delete', 'reaction', 'hide', 'clear', 'expire') then perform public.cx_fail('invalid_request'); end if;
  if p_client_id is null then perform public.cx_fail('invalid_request'); end if;
  -- "Delete for me" and "empty the chat" are for the same person's other devices: which messages
  -- they are about travels sealed, and the server is not told.
  if p_kind in ('hide', 'clear') then
    if coalesce(cardinality(p_message_ids), 0) <> 0 then perform public.cx_fail('invalid_request'); end if;
  elsif v_message is null or cardinality(p_message_ids) <> 1 then
    perform public.cx_fail('invalid_request');
  end if;
  if p_kind in ('edit', 'delete', 'hide', 'clear') and p_ciphertext is null then perform public.cx_fail('invalid_request'); end if;
  if p_ciphertext is not null and char_length(p_ciphertext) not between 24 and (case when p_kind in ('edit', 'hide') then 24000 else 400 end) then
    perform public.cx_fail('invalid_request');
  end if;
  -- A retry of something already taken in changes nothing.
  if exists (select 1 from public.sent where sender_id = v_me.id and client_id = p_client_id) then
    return jsonb_build_object('ok', true, 'events', '[]'::jsonb, 'deletePaths', '[]'::jsonb);
  end if;
  if public.cx_rate_hit('act:' || v_me.id, 60) > 240 then perform public.cx_fail('rate_limited'); end if;

  v_members := public.cx_member_ids(p_conversation);
  v_can_send := public.cx_are_friends(v_conv.user_low, v_conv.user_high) and not public.cx_blocked(v_conv.user_low, v_conv.user_high);
  -- What the server still remembers of the message: who sent it and when.
  select * into v_origin from public.sent where item_id = v_message and kind = 'message';
  if v_origin.item_id is not null and v_origin.conversation_id <> p_conversation then perform public.cx_fail('not_found'); end if;

  if p_kind = 'edit' then
    if not v_can_send then perform public.cx_fail('cannot_send'); end if;
    if v_origin.item_id is null or v_origin.sender_id <> v_me.id then perform public.cx_fail('not_found'); end if;
    -- Fifteen minutes, plus the seconds the app holds a change so it can be undone.
    if v_origin.created_at < now() - interval '16 minutes' then perform public.cx_fail('too_late'); end if;
    v_to := v_members;
    v_body := jsonb_build_object('clientId', p_client_id, 'ciphertext', p_ciphertext, 'keyVersions', to_jsonb(coalesce(p_key_versions, '{}')));
  elsif p_kind = 'delete' then
    if v_origin.item_id is not null and v_origin.sender_id <> v_me.id then perform public.cx_fail('not_found'); end if;
    -- The copies that had not arrived, and the edits behind them, never will.
    with gone as (
      delete from public.queue
      where message_id = v_message and conversation_id = p_conversation and sender_id = v_me.id and kind in ('message', 'edit')
      returning media_ids
    )
    select coalesce(array_agg(distinct m), '{}') into v_media from gone, unnest(gone.media_ids) as m;
    delete from public.queue where message_id = v_message and conversation_id = p_conversation and kind in ('reaction', 'expire');
    v_to := v_members;
    v_body := jsonb_build_object('clientId', p_client_id, 'ciphertext', p_ciphertext, 'keyVersions', to_jsonb(coalesce(p_key_versions, '{}')));
  elsif p_kind = 'reaction' then
    if p_ciphertext is not null and not v_can_send then perform public.cx_fail('cannot_send'); end if;
    -- Only the last reaction of a person to a message matters.
    delete from public.queue where message_id = v_message and conversation_id = p_conversation and kind = 'reaction' and sender_id = v_me.id;
    v_to := v_members;
    v_body := jsonb_build_object('ciphertext', p_ciphertext);
  elsif p_kind in ('hide', 'clear') then
    if p_kind = 'clear' then
      update public.conversation_members set cleared_at = now(), last_read_at = now()
      where conversation_id = p_conversation and user_id = v_me.id;
    end if;
    v_to := array[v_me.id];
    v_body := jsonb_build_object('clientId', p_client_id, 'ciphertext', p_ciphertext);
  else
    -- Only whoever received the photo opens it.
    if v_origin.item_id is not null and v_origin.sender_id = v_me.id then perform public.cx_fail('not_found'); end if;
    with gone as (
      delete from public.queue
      where message_id = v_message and conversation_id = p_conversation and kind = 'message' and sender_id <> v_me.id
        and coalesce((body -> 'message' ->> 'ephemeral')::boolean, false)
      returning media_ids
    )
    select coalesce(array_agg(distinct m), '{}') into v_media from gone, unnest(gone.media_ids) as m;
    v_to := v_members;
    v_body := '{}'::jsonb;
  end if;

  insert into public.sent (sender_id, client_id, item_id, conversation_id, kind) values (v_me.id, p_client_id, p_client_id, p_conversation, p_kind);
  v_item := public.cx_enqueue(v_to, p_client_id, p_kind, p_conversation, v_message, v_me.id, v_device, v_body);
  return jsonb_build_object(
    'ok', true,
    'item', v_item,
    'deletePaths', public.cx_drop_unqueued(v_media),
    'events', public.cx_fanout(v_to, jsonb_build_object('type', 'item', 'item', v_item))
  );
end $$;

-- ---------------------------------------------------------------------------
-- Read marks, the chat list and emptying a chat
-- ---------------------------------------------------------------------------

-- "It reached my phone" and "I have read it", up to the newest message this phone has (p_through).
-- A 1 to 1 chat has no rows to look at, so the chat's own date of its last message is the limit.
create function public.cx_mark_through(p_sid text, p_conversation uuid, p_read boolean, p_through timestamptz default null) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_mine public.conversation_members := public.cx_membership(v_me.id, p_conversation);
  v_last timestamptz;
begin
  select last_message_at into v_last from public.conversations where id = p_conversation;
  if p_through is not null then v_last := least(v_last, p_through); end if;
  if v_last is null then return jsonb_build_object('ok', true, 'events', '[]'::jsonb); end if;
  if coalesce(v_mine.last_delivered_at, '-infinity') >= v_last and (not p_read or coalesce(v_mine.last_read_at, '-infinity') >= v_last) then
    return jsonb_build_object('ok', true, 'events', '[]'::jsonb);
  end if;
  update public.conversation_members
  set last_delivered_at = greatest(coalesce(last_delivered_at, '-infinity'), v_last),
      last_read_at = case when p_read then greatest(coalesce(last_read_at, '-infinity'), v_last) else last_read_at end
  where conversation_id = p_conversation and user_id = v_me.id
  returning * into v_mine;
  return jsonb_build_object('ok', true, 'events', public.cx_fanout(public.cx_member_ids(p_conversation), jsonb_build_object(
    'type', 'receipt', 'conversationId', p_conversation, 'userId', v_me.id,
    'lastDeliveredAt', v_mine.last_delivered_at, 'lastReadAt', v_mine.last_read_at)));
end $$;

-- The same chat as before. In a 1 to 1 chat the unread count and the last message are the
-- phone's to work out from its own copy: the server has neither (unread and lastMessage are null).
create or replace function public.cx_conversation(p_conversation uuid, p_viewer uuid) returns jsonb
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
      select jsonb_agg((case when public.cx_blocked(p_viewer, p.id) then public.cx_stranger(p) else public.cx_user(p) end) || jsonb_build_object(
        'role', m.role, 'lastReadAt', m.last_read_at, 'lastDeliveredAt', m.last_delivered_at
      ) order by (m.role = 'owner') desc, m.joined_at, p.username)
      from public.conversation_members m join public.profiles p on p.id = m.user_id
      where m.conversation_id = c.id
    ),
    'unread', case when c.kind = 'direct' then null else (
      select count(*) from public.messages x
      where x.conversation_id = c.id and x.sender_id <> p_viewer and x.unsent_at is null
        and x.created_at > greatest(coalesce(me.last_read_at, me.joined_at), coalesce(me.cleared_at, me.joined_at))
    ) end,
    'lastMessage', (
      select public.cx_message(x) from public.messages x
      where x.conversation_id = c.id
        and x.created_at >= me.joined_at
        and (me.cleared_at is null or x.created_at > me.cleared_at)
        and not exists (select 1 from public.hidden_messages h where h.user_id = p_viewer and h.message_id = x.id)
      order by x.seq desc limit 1
    )
  )
  from public.conversations c
  join public.conversation_members me on me.conversation_id = c.id and me.user_id = p_viewer
  where c.id = p_conversation
$$;

-- p_patch may carry: mutedUntil (timestamp or null), archived (boolean), clear (true: empty it for me).
-- Emptying a 1 to 1 chat happens on the phones, through cx_act: here it only moves the dates.
create or replace function public.cx_conversation_prefs(p_sid text, p_conversation uuid, p_patch jsonb) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_clear boolean := coalesce((p_patch ->> 'clear')::boolean, false);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  update public.conversation_members
  set muted_until = case when p_patch ? 'mutedUntil' then (p_patch ->> 'mutedUntil')::timestamptz else muted_until end,
      archived = case when p_patch ? 'archived' then (p_patch ->> 'archived')::boolean else archived end,
      cleared_at = case when v_clear then now() else cleared_at end,
      last_read_at = case when v_clear then now() else last_read_at end
  where conversation_id = p_conversation and user_id = v_me.id;
  return jsonb_build_object('conversation', public.cx_conversation(p_conversation, v_me.id));
end $$;

-- ---------------------------------------------------------------------------
-- Files and housekeeping
-- ---------------------------------------------------------------------------

-- Whether the caller may download a file: their own, an avatar, one in a group message they can
-- see, or one in a 1 to 1 message still on its way to them.
create or replace function public.cx_media_access(p_sid text, p_id uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_media public.media;
begin
  select * into v_media from public.media where id = p_id;
  if not found then perform public.cx_fail('not_found'); end if;
  if v_media.owner_id <> v_me.id and v_media.kind <> 'avatar' and not exists (
    select 1 from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
    where m.media_ids @> array[p_id] and m.created_at >= cm.joined_at
  ) and not exists (
    select 1 from public.queue q where q.user_id = v_me.id and q.media_ids @> array[p_id] and q.expires_at > now()
  ) then
    perform public.cx_fail('not_found');
  end if;
  if v_media.kind = 'avatar' and v_media.owner_id <> v_me.id and public.cx_blocked(v_me.id, v_media.owner_id) then perform public.cx_fail('not_found'); end if;
  return jsonb_build_object('path', v_media.storage_path, 'kind', v_media.kind, 'size', v_media.byte_size);
end $$;

-- Once a day. What nobody collected in 30 days goes, with the devices unseen for that long that
-- have nothing left waiting, and the notes of what was sent. A file stays only while a group message or a queue needs it.
create or replace function public.cx_purge() returns jsonb
language plpgsql as $$
declare
  v_paths jsonb;
begin
  delete from public.sessions where expires_at < now();
  delete from public.rate_limits where window_start < now() - interval '15 days';
  delete from public.error_logs where created_at < now() - interval '30 days';
  delete from public.queue where expires_at < now();
  -- A device unseen for 30 days goes once nothing waits for it: what it still has pending is not
  -- lost because its owner was away, it expires item by item.
  delete from public.devices d where d.last_seen_at < now() - interval '30 days'
    and not exists (select 1 from public.queue q where q.user_id = d.user_id and q.device_id = d.id);
  delete from public.sent where created_at < now() - interval '30 days';
  with gone as (
    delete from public.media x
    where x.created_at < now() - interval '1 day'
      and not exists (select 1 from public.messages m where m.media_ids @> array[x.id])
      and not exists (select 1 from public.queue q where q.media_ids @> array[x.id])
      and not exists (select 1 from public.profiles p where p.avatar_media_id = x.id)
    returning storage_path
  )
  select coalesce(jsonb_agg(storage_path), '[]'::jsonb) into v_paths from gone;
  return jsonb_build_object('deletePaths', v_paths);
end $$;

-- Only the server calls these.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in (
      'cx_device', 'cx_device_of', 'cx_item', 'cx_enqueue', 'cx_drop_unqueued', 'cx_queue', 'cx_ack', 'cx_act', 'cx_mark_through'
    )
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.signature);
    execute format('grant execute on function %s to service_role', f.signature);
  end loop;
end $$;

notify pgrst, 'reload schema';
