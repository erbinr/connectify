-- Connectify 0007: what a phone needs to keep every chat on its own disk.
-- 1. Each message remembers when it last changed (unsent, opened and gone, a reaction put or taken).
-- 2. cx_sync answers what changed since the last time the phone asked, across all its chats.
-- 3. cx_message_seqs answers which messages still stand in one chat, so the phone can drop the
--    ones that no longer exist (the sender closed the account, they were hidden on another device).
-- Nothing is deleted and no content is touched.

alter table public.messages add column changed_at timestamptz;
update public.messages m
set changed_at = greatest(
  m.created_at,
  coalesce(m.unsent_at, m.created_at),
  coalesce(m.expired_at, m.created_at),
  coalesce((select max(r.created_at) from public.reactions r where r.message_id = m.id), m.created_at)
);
alter table public.messages alter column changed_at set default now();
alter table public.messages alter column changed_at set not null;
create index messages_changed_idx on public.messages (conversation_id, changed_at, seq);

-- "Delete for me" on one phone has to reach the other phones of the same person.
alter table public.hidden_messages add column hidden_at timestamptz not null default now();
create index hidden_messages_user_idx on public.hidden_messages (user_id, hidden_at);

create function public.cx_touch_message() returns trigger
language plpgsql as $$
begin
  new.changed_at := now();
  return new;
end $$;

create trigger messages_touch before update on public.messages
for each row execute function public.cx_touch_message();

create function public.cx_touch_reacted() returns trigger
language plpgsql as $$
begin
  if tg_op = 'DELETE' then
    update public.messages set changed_at = now() where id = old.message_id;
    return old;
  end if;
  update public.messages set changed_at = now() where id = new.message_id;
  return new;
end $$;

create trigger reactions_touch after insert or update or delete on public.reactions
for each row execute function public.cx_touch_reacted();

-- Everything this person may see that changed after (p_since, p_after), oldest change first.
-- The phone sends back the "since" and "after" of the last answer, untouched. With no p_since
-- it gets only a starting point: the history of each chat comes from cx_messages, newest first.
-- The starting point sits 30 seconds in the past, so a change still being written when the
-- phone asked is answered again next time. Receiving a message twice changes nothing.
create function public.cx_sync(p_sid text, p_since timestamptz default null, p_after bigint default 0, p_limit integer default 200) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_limit integer := least(greatest(coalesce(p_limit, 200), 1), 500);
  v_after bigint := coalesce(p_after, 0);
  v_floor timestamptz := now() - interval '30 seconds';
  v_items jsonb;
  v_count integer;
  v_last_at timestamptz;
  v_last_seq bigint;
begin
  if p_since is null then
    return jsonb_build_object('messages', '[]'::jsonb, 'hidden', '[]'::jsonb, 'cleared', '[]'::jsonb,
      'since', v_floor, 'after', 0, 'more', false);
  end if;

  select coalesce(jsonb_agg(public.cx_message(x) order by x.changed_at, x.seq), '[]'::jsonb), count(*),
    max(x.changed_at), (array_agg(x.seq order by x.changed_at desc, x.seq desc))[1]
  into v_items, v_count, v_last_at, v_last_seq
  from (
    select m.*
    from public.conversation_members cm
    join public.messages m on m.conversation_id = cm.conversation_id
    where cm.user_id = v_me.id
      and (m.changed_at, m.seq) > (p_since, v_after)
      and (cm.cleared_at is null or m.created_at > cm.cleared_at)
      and m.created_at >= cm.joined_at
      and not exists (select 1 from public.hidden_messages h where h.user_id = v_me.id and h.message_id = m.id)
    order by m.changed_at, m.seq
    limit v_limit
  ) x;

  return jsonb_build_object(
    'messages', v_items,
    'hidden', coalesce((
      select jsonb_agg(h.message_id) from public.hidden_messages h
      where h.user_id = v_me.id and h.hidden_at > p_since
    ), '[]'::jsonb),
    'cleared', coalesce((
      select jsonb_agg(jsonb_build_object('conversationId', cm.conversation_id, 'clearedAt', cm.cleared_at))
      from public.conversation_members cm
      where cm.user_id = v_me.id and cm.cleared_at > p_since
    ), '[]'::jsonb),
    'more', v_count = v_limit,
    'since', case when v_count = v_limit then v_last_at when v_floor > p_since then v_floor else p_since end,
    'after', case when v_count = v_limit then v_last_seq when v_floor > p_since then 0 else v_after end
  );
end $$;

-- The seq of every message of one chat that this person may still see, from p_from up.
create function public.cx_message_seqs(p_sid text, p_conversation uuid, p_from bigint default null) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid);
  v_mine public.conversation_members := public.cx_membership(v_me.id, p_conversation);
begin
  return jsonb_build_object(
    'clearedAt', v_mine.cleared_at,
    'seqs', coalesce((
      select jsonb_agg(m.seq order by m.seq)
      from public.messages m
      where m.conversation_id = p_conversation
        and (p_from is null or m.seq >= p_from)
        and (v_mine.cleared_at is null or m.created_at > v_mine.cleared_at)
        and m.created_at >= v_mine.joined_at
        and not exists (select 1 from public.hidden_messages h where h.user_id = v_me.id and h.message_id = m.id)
    ), '[]'::jsonb)
  );
end $$;

-- Only the server calls these.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('cx_sync', 'cx_message_seqs', 'cx_touch_message', 'cx_touch_reacted')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.signature);
    execute format('grant execute on function %s to service_role', f.signature);
  end loop;
end $$;

notify pgrst, 'reload schema';
