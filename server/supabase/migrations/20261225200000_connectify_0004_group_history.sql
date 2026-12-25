-- Connectify 0004: a new member of a group no longer gets the last second before joining.
-- Those messages were sealed with a key the new member never receives, so they could only
-- show as unreadable. Same function as in 0002, without that allowance.

-- Newest first, p_limit at a time; p_before is the seq of the oldest one already loaded.
create or replace function public.cx_messages(p_sid text, p_conversation uuid, p_before bigint default null, p_limit integer default 50) returns jsonb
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
      and m.created_at >= v_mine.joined_at
      and not exists (select 1 from public.hidden_messages h where h.user_id = v_me.id and h.message_id = m.id)
    order by m.seq desc limit v_limit
  ) x;
  return jsonb_build_object('messages', v_items, 'more', jsonb_array_length(v_items) = v_limit);
end $$;

notify pgrst, 'reload schema';
