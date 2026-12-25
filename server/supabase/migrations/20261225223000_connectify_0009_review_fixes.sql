-- Connectify 0009: fixes from the review of the first version.
-- 1. A group key no longer disappears for everyone when whoever made it deletes the account, and
--    each copy says which public key sealed it, so a new phone can open it after that person left
--    or changed key.
-- 2. Changing the encryption key reaches the groups at once, not only the contacts.
-- 3. Somebody blocked, or no longer a contact, cannot react in the 1 to 1 chat. While there is a
--    block, neither side sees when the other was last online.
-- 4. A friend request does not show when either side was last online: only contacts see it.
-- 5. A new member of a group gets nothing from before joining: not the last message in the list, nor a file, nor a reaction.
-- No row is deleted.

alter table public.group_keys add column wrapper_key text;
update public.group_keys k set wrapper_key = p.public_key from public.profiles p where p.id = k.wrapped_by;
alter table public.group_keys add constraint group_keys_wrapper_key check (wrapper_key is null or wrapper_key ~ '^[A-Za-z0-9+/]{43}=$');
alter table public.group_keys alter column wrapped_by drop not null;
alter table public.group_keys drop constraint group_keys_wrapped_by_fkey;
alter table public.group_keys add constraint group_keys_wrapped_by_fkey
  foreign key (wrapped_by) references public.profiles (id) on delete set null;

-- p_keys: [{userId, wrappedKey}], the new group key wrapped for each member by the caller.
create or replace function public.cx_store_group_keys(p_conversation uuid, p_epoch integer, p_by uuid, p_keys jsonb) returns void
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
  insert into public.group_keys (conversation_id, epoch, user_id, wrapped_by, wrapper_key, wrapped_key)
  select p_conversation, p_epoch, (k ->> 'userId')::uuid, p_by, (select public_key from public.profiles where id = p_by), k ->> 'wrappedKey' from jsonb_array_elements(p_keys) k;
  update public.conversations set epoch = p_epoch, needs_rotation = false where id = p_conversation;
end $$;

-- wrappedBy is null when that person deleted the account; wrapperKey is always the key it was sealed with.
create or replace function public.cx_group_keys(p_sid text, p_conversation uuid) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
begin
  perform public.cx_membership(v_me.id, p_conversation);
  return jsonb_build_object('keys', coalesce((
    select jsonb_agg(jsonb_build_object('epoch', k.epoch, 'wrappedBy', k.wrapped_by, 'wrapperKey', k.wrapper_key, 'wrappedKey', k.wrapped_key) order by k.epoch)
    from public.group_keys k where k.conversation_id = p_conversation and k.user_id = v_me.id
  ), '[]'::jsonb));
end $$;

-- A new phone without the old key: contacts and groups learn that the key changed.
create or replace function public.cx_set_public_key(p_sid text, p_public_key text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_groups jsonb;
begin
  if p_public_key is null or p_public_key !~ '^[A-Za-z0-9+/]{43}=$' then perform public.cx_fail('invalid_key'); end if;
  if p_public_key = v_me.public_key then return jsonb_build_object('user', public.cx_self(v_me), 'events', '[]'::jsonb); end if;
  update public.profiles set public_key = p_public_key, key_version = key_version + 1 where id = v_me.id returning * into v_me;
  -- Group keys wrapped for the old key are useless now: every group of this account needs a new one.
  delete from public.group_keys where user_id = v_me.id;
  update public.conversations set needs_rotation = true
  where kind = 'group' and id in (select conversation_id from public.conversation_members where user_id = v_me.id);
  -- Its members may not be contacts: without this they would seal the next group key for the old one.
  select coalesce(jsonb_agg(e.item), '[]'::jsonb) into v_groups
  from public.conversation_members m
  join public.conversations c on c.id = m.conversation_id and c.kind = 'group'
  cross join lateral jsonb_array_elements(public.cx_group_event(c.id)) e(item)
  where m.user_id = v_me.id;
  return jsonb_build_object(
    'user', public.cx_self(v_me),
    'events', public.cx_fanout(array(select public.cx_friend_ids(v_me.id)), jsonb_build_object('type', 'user', 'user', public.cx_user(v_me))) || v_groups
  );
end $$;

-- What somebody who is not a contact yet may see: the same, without the last connection.
create function public.cx_stranger(p public.profiles) returns jsonb
language sql stable as $$
  select public.cx_user(p) || jsonb_build_object('lastSeenAt', null)
$$;

revoke all on function public.cx_stranger(public.profiles) from public, anon, authenticated;
grant execute on function public.cx_stranger(public.profiles) to service_role;

create or replace function public.cx_friend_request(p_sid text, p_username text, p_pin text) returns jsonb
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
  if v_row.status = 'pending' then return jsonb_build_object('status', 'sent', 'user', public.cx_stranger(v_other), 'events', '[]'::jsonb); end if;
  perform public.cx_rate_hit('friend_req:' || v_me.id, 86400);
  insert into public.friendships (user_low, user_high, requester_id, status, via) values (v_low, v_high, v_me.id, 'pending', v_via);
  return jsonb_build_object(
    'status', 'sent',
    'user', public.cx_stranger(v_other),
    'events', jsonb_build_array(jsonb_build_object('to', v_other.id, 'event', jsonb_build_object('type', 'friend_request', 'user', public.cx_stranger(v_me)))),
    'push', jsonb_build_array(jsonb_build_object('userId', v_other.id, 'kind', 'friend_request', 'fromId', v_me.id))
  );
end $$;

create or replace function public.cx_friends(p_sid text) returns jsonb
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
      select jsonb_agg(public.cx_stranger(p) || jsonb_build_object('requestedAt', f.created_at) order by f.created_at desc)
      from public.friendships f join public.profiles p on p.id = f.requester_id
      where (f.user_low = v_me.id or f.user_high = v_me.id) and f.status = 'pending' and f.requester_id <> v_me.id
    ), '[]'::jsonb),
    'outgoing', coalesce((
      select jsonb_agg(public.cx_stranger(p) || jsonb_build_object('requestedAt', f.created_at) order by f.created_at desc)
      from public.friendships f
      join public.profiles p on p.id = case when f.user_low = v_me.id then f.user_high else f.user_low end
      where (f.user_low = v_me.id or f.user_high = v_me.id) and f.status = 'pending' and f.requester_id = v_me.id
    ), '[]'::jsonb)
  );
end $$;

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
    'unread', (
      select count(*) from public.messages x
      where x.conversation_id = c.id and x.sender_id <> p_viewer and x.unsent_at is null
        and x.created_at > greatest(coalesce(me.last_read_at, me.joined_at), coalesce(me.cleared_at, me.joined_at))
    ),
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

-- p_ciphertext null takes the reaction off, which is always allowed.
create or replace function public.cx_react(p_sid text, p_message_id uuid, p_ciphertext text, p_epoch integer) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_msg public.messages;
  v_conv public.conversations;
begin
  select m.* into v_msg
  from public.messages m join public.conversation_members cm on cm.conversation_id = m.conversation_id and cm.user_id = v_me.id
  where m.id = p_message_id and m.unsent_at is null and m.created_at >= cm.joined_at;
  if not found then perform public.cx_fail('not_found'); end if;
  if p_ciphertext is null then
    delete from public.reactions where message_id = p_message_id and user_id = v_me.id;
  else
    select * into v_conv from public.conversations where id = v_msg.conversation_id;
    if v_conv.kind = 'direct' and (not public.cx_are_friends(v_conv.user_low, v_conv.user_high) or public.cx_blocked(v_conv.user_low, v_conv.user_high)) then
      perform public.cx_fail('cannot_send');
    end if;
    insert into public.reactions (message_id, user_id, ciphertext, epoch) values (p_message_id, v_me.id, p_ciphertext, coalesce(p_epoch, 0))
    on conflict (message_id, user_id) do update set ciphertext = excluded.ciphertext, epoch = excluded.epoch, created_at = now();
  end if;
  return jsonb_build_object(
    'message', public.cx_message(v_msg),
    'events', public.cx_fanout(public.cx_member_ids(v_msg.conversation_id), jsonb_build_object('type', 'message', 'message', public.cx_message(v_msg)))
  );
end $$;

-- Whether the caller may download a file: their own, an avatar, or one in a message they can see.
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
  ) then
    perform public.cx_fail('not_found');
  end if;
  if v_media.kind = 'avatar' and v_media.owner_id <> v_me.id and public.cx_blocked(v_me.id, v_media.owner_id) then perform public.cx_fail('not_found'); end if;
  return jsonb_build_object('path', v_media.storage_path, 'kind', v_media.kind, 'size', v_media.byte_size);
end $$;

notify pgrst, 'reload schema';
