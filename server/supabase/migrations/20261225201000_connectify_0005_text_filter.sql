-- Connectify 0005: the text filter compares whole words, and the foreign keys get their indexes.
--
-- The filter of 0002 looked for each banned term anywhere in the text with the spaces taken out,
-- so "Me encanta conocer gente" or "Vendo artículos" were refused. Now the text is split into
-- words and each term says how it matches:
--
--   word     the whole word, or its plural                    "culo" stops "culos", not "artículos"
--   prefix   the start of a word                              "desnud" stops "desnudos"
--   part     anywhere inside a word, for unmistakable terms   "porn" stops "superporno"
--
-- Letters spelled apart ("p u t a", "p.o.r.n.o") are joined before splitting, and digits or
-- signs used as letters ("p0rn0", "put@") are read as the letters they stand for, as before.
-- No row of any other table is touched.

alter table public.banned_terms add column if not exists kind text not null default 'word';
alter table public.banned_terms drop constraint if exists banned_terms_kind;
alter table public.banned_terms add constraint banned_terms_kind check (kind in ('word', 'prefix', 'part'));

update public.banned_terms set kind = 'part'
where term in ('connectify', 'porn', 'porno', 'xxx', 'sexcam', 'onlyfans', 'mierda', 'maricon', 'fuck', 'bitch', 'pussy', 'whore',
               'nigger', 'nigga', 'faggot', 'hitler', 'violador', 'rapist', 'pedofil', 'pedophil', 'childporn');
update public.banned_terms set kind = 'prefix'
where term in ('desnud', 'violar', 'suicid', 'terrorist', 'terrorista', 'moderador', 'moderator');

-- The words of a text, each one folded to plain lowercase letters.
create or replace function public.cx_words(p_text text) returns text[]
language sql immutable as $$
  select coalesce(array_agg(w.word) filter (where w.word <> ''), '{}')
  from (
    select public.cx_fold(piece) as word
    from regexp_split_to_table(
      -- Single letters in a row, whatever separates them, become one word.
      regexp_replace(
        replace(translate(lower(coalesce(p_text, '')), 'áàäâãéèëêíìïîóòöôõúùüûñç', 'aaaaaeeeeiiiiooooouuuunc'), '_', ' '),
        '\m([a-z0-9])\M[^a-z0-9]+(?=[a-z0-9]\M)', '\1', 'g'
      ),
      '[^a-z0-9@$]+'
    ) piece
  ) w
$$;

create or replace function public.cx_text_ok(p_text text) returns boolean
language sql stable as $$
  select not exists (
    select 1
    from unnest(public.cx_words(p_text)) w(word)
    join public.banned_terms b on
      (b.kind = 'part' and position(b.term in w.word) > 0)
      or (b.kind = 'prefix' and left(w.word, char_length(b.term)) = b.term)
      or (b.kind = 'word' and w.word in (b.term, b.term || 's', b.term || 'es'))
  )
$$;

revoke all on function public.cx_words(text) from public, anon, authenticated;
grant execute on function public.cx_words(text) to service_role;

-- Deleting an account or a chat follows these references: without an index each one scans its table.
create index if not exists admin_actions_admin_id_idx on public.admin_actions (admin_id);
create index if not exists admin_actions_report_id_idx on public.admin_actions (report_id);
create index if not exists apns_tokens_session_hash_idx on public.apns_tokens (session_hash);
create index if not exists calls_conversation_id_idx on public.calls (conversation_id);
create index if not exists conversations_created_by_idx on public.conversations (created_by);
create index if not exists favorites_friend_id_idx on public.favorites (friend_id);
create index if not exists friendships_requester_id_idx on public.friendships (requester_id);
create index if not exists group_keys_user_id_idx on public.group_keys (user_id);
create index if not exists group_keys_wrapped_by_idx on public.group_keys (wrapped_by);
create index if not exists hidden_messages_message_id_idx on public.hidden_messages (message_id);
create index if not exists profiles_avatar_media_id_idx on public.profiles (avatar_media_id);
create index if not exists reactions_user_id_idx on public.reactions (user_id);
create index if not exists reports_reporter_id_idx on public.reports (reporter_id);
create index if not exists reports_resolved_by_idx on public.reports (resolved_by);
create index if not exists reports_target_user_id_idx on public.reports (target_user_id);

notify pgrst, 'reload schema';
