-- Connectify 0006: usernames that pass for the team are refused.
--
-- With whole-word matching (0005), "admin1", "soporte1" or "adminoficial" got through, and somebody
-- could pose as the team. In a username, any part between underscores that starts with one of the
-- team's words is now refused, reading digits as letters as everywhere else. Names and bios keep the
-- rules of 0005: "administración" is an ordinary word there. No data is touched.

create or replace function public.cx_username_free(p_sid text, p_username text) returns jsonb
language plpgsql as $$
declare
  v_me public.profiles := public.cx_auth(p_sid, false);
  v_name text := lower(trim(p_username));
begin
  if v_name !~ '^[a-z0-9_]{3,20}$' then return jsonb_build_object('free', false, 'reason', 'format'); end if;
  if v_name in ('admin', 'connectify', 'soporte', 'support', 'ayuda', 'help', 'system', 'root', 'apple', 'google')
     or not public.cx_text_ok(v_name)
     or exists (
       select 1
       from unnest(public.cx_words(v_name)) w(word),
            unnest(array['admin', 'soporte', 'support', 'moderador', 'moderator', 'staff', 'oficial', 'official']) r(stem)
       where left(w.word, char_length(r.stem)) = r.stem
     ) then
    return jsonb_build_object('free', false, 'reason', 'not_allowed');
  end if;
  if exists (select 1 from public.profiles where username = v_name and id <> v_me.id) then
    return jsonb_build_object('free', false, 'reason', 'taken');
  end if;
  return jsonb_build_object('free', true);
end $$;

notify pgrst, 'reload schema';
