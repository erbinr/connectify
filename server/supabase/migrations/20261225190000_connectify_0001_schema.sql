-- Connectify 0001: tables.
--
-- Only the server reaches this database, as service_role. Every table has row
-- level security forced and no policy, so anon and authenticated read nothing.
-- Message bodies, reactions and media arrive already encrypted by the phones:
-- nothing here can read them. There is no column for location, IP or EXIF.

-- The roles exist in Supabase. A plain Postgres (tests) gets them empty.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin; end if;
end $$;

create table public.profiles (
  id uuid primary key default gen_random_uuid(),
  -- Null until the person picks one, right after the first sign-in.
  username text unique,
  display_name text,
  bio text,
  -- Only to check the minimum age. Never sent to another account.
  birth_date date,
  avatar_media_id uuid,
  accent_color text not null default '#2aabee',
  -- X25519 public key (base64, 32 bytes). The private half never leaves the phone.
  public_key text,
  key_version integer not null default 0,
  -- 6 characters from 0-9 and AEIOU. Fixed until the person asks for another.
  pin text unique,
  role text not null default 'user',
  status text not null default 'active',
  suspended_reason text,
  terms_accepted_at timestamptz,
  show_last_seen boolean not null default true,
  last_seen_at timestamptz,
  created_at timestamptz not null default now(),
  constraint profiles_username_format check (username is null or username ~ '^[a-z0-9_]{3,20}$'),
  constraint profiles_display_name_len check (display_name is null or char_length(display_name) between 1 and 40),
  constraint profiles_bio_len check (bio is null or char_length(bio) <= 160),
  constraint profiles_accent check (accent_color ~ '^#[0-9a-f]{6}$'),
  constraint profiles_public_key check (public_key is null or public_key ~ '^[A-Za-z0-9+/]{43}=$'),
  constraint profiles_pin check (pin is null or pin ~ '^[0-9AEIOU]{6}$'),
  constraint profiles_role check (role in ('user', 'admin', 'demo')),
  constraint profiles_status check (status in ('active', 'suspended'))
);

create table public.identities (
  provider text not null,
  subject text not null,
  user_id uuid not null references public.profiles (id) on delete cascade,
  email text,
  -- Sign in with Apple: kept only to revoke the grant when the account is deleted.
  apple_refresh_token text,
  created_at timestamptz not null default now(),
  primary key (provider, subject),
  constraint identities_provider check (provider in ('apple', 'google'))
);
create index identities_user_idx on public.identities (user_id);

create table public.sessions (
  -- SHA-256 of the bearer token. The token itself is never stored.
  token_hash text primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  device_name text,
  created_at timestamptz not null default now(),
  last_used_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create index sessions_user_idx on public.sessions (user_id);
create index sessions_expires_idx on public.sessions (expires_at);

create table public.apns_tokens (
  token text primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  session_hash text references public.sessions (token_hash) on delete cascade,
  kind text not null,
  sandbox boolean not null default false,
  updated_at timestamptz not null default now(),
  constraint apns_tokens_kind check (kind in ('alert', 'voip')),
  constraint apns_tokens_format check (token ~ '^[0-9a-f]{32,200}$')
);
create index apns_tokens_user_idx on public.apns_tokens (user_id);

create table public.rate_limits (
  bucket text not null,
  window_start timestamptz not null,
  count integer not null default 0,
  primary key (bucket, window_start)
);

-- Words that a username, a name, a bio or a group title cannot contain.
create table public.banned_terms (
  term text primary key,
  constraint banned_terms_format check (term = lower(term) and char_length(term) between 3 and 40)
);

create table public.friendships (
  user_low uuid not null references public.profiles (id) on delete cascade,
  user_high uuid not null references public.profiles (id) on delete cascade,
  requester_id uuid not null references public.profiles (id) on delete cascade,
  status text not null,
  via text not null,
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  primary key (user_low, user_high),
  constraint friendships_order check (user_low < user_high),
  constraint friendships_requester check (requester_id in (user_low, user_high)),
  constraint friendships_status check (status in ('pending', 'accepted')),
  constraint friendships_via check (via in ('username', 'pin'))
);
create index friendships_high_idx on public.friendships (user_high);

create table public.favorites (
  user_id uuid not null references public.profiles (id) on delete cascade,
  friend_id uuid not null references public.profiles (id) on delete cascade,
  primary key (user_id, friend_id)
);

create table public.blocks (
  blocker_id uuid not null references public.profiles (id) on delete cascade,
  blocked_id uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  constraint blocks_no_self check (blocker_id <> blocked_id)
);
create index blocks_blocked_idx on public.blocks (blocked_id);

create table public.conversations (
  id uuid primary key default gen_random_uuid(),
  kind text not null,
  user_low uuid references public.profiles (id) on delete cascade,
  user_high uuid references public.profiles (id) on delete cascade,
  -- Groups only. Not encrypted: it is what a report about the group shows.
  title text,
  avatar_emoji text,
  created_by uuid references public.profiles (id) on delete set null,
  -- Groups only: which group key is current, and whether someone left since it was made.
  epoch integer not null default 0,
  needs_rotation boolean not null default false,
  created_at timestamptz not null default now(),
  last_message_at timestamptz,
  constraint conversations_pair unique (user_low, user_high),
  constraint conversations_kind check (kind in ('direct', 'group')),
  constraint conversations_shape check (
    (kind = 'direct' and user_low is not null and user_high is not null and user_low < user_high and title is null)
    or (kind = 'group' and user_low is null and user_high is null and title is not null)
  ),
  constraint conversations_title_len check (title is null or char_length(title) between 1 and 60)
);
create index conversations_high_idx on public.conversations (user_high);

create table public.conversation_members (
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null default 'member',
  joined_at timestamptz not null default now(),
  last_delivered_at timestamptz,
  last_read_at timestamptz,
  muted_until timestamptz,
  archived boolean not null default false,
  -- "Empty the chat" or "delete the chat", only for this person.
  cleared_at timestamptz,
  primary key (conversation_id, user_id),
  constraint conversation_members_role check (role in ('owner', 'member'))
);
create index conversation_members_user_idx on public.conversation_members (user_id);

-- A group key, wrapped for one member by another member. Opaque to the server.
create table public.group_keys (
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  epoch integer not null,
  user_id uuid not null references public.profiles (id) on delete cascade,
  wrapped_by uuid not null references public.profiles (id) on delete cascade,
  wrapped_key text not null,
  created_at timestamptz not null default now(),
  primary key (conversation_id, epoch, user_id),
  constraint group_keys_len check (char_length(wrapped_key) between 40 and 400)
);

-- A file in the private bucket. Photos and voice notes are encrypted on the phone;
-- an avatar is not, because the people you add have to see it.
create table public.media (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null,
  storage_path text not null unique,
  byte_size integer not null,
  created_at timestamptz not null default now(),
  constraint media_kind check (kind in ('blob', 'avatar')),
  constraint media_size check (byte_size > 0 and byte_size <= 26214400)
);
create index media_owner_idx on public.media (owner_id);

alter table public.profiles
  add constraint profiles_avatar_fk foreign key (avatar_media_id) references public.media (id) on delete set null;

create table public.messages (
  id uuid primary key default gen_random_uuid(),
  seq bigint generated always as identity unique,
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  sender_id uuid not null references public.profiles (id) on delete cascade,
  client_id uuid not null,
  -- Encrypted on the sender's phone (base64). Null once unsent, or for a system line.
  ciphertext text,
  epoch integer not null default 0,
  -- The key versions of both sides when it was encrypted, to tell a stale key apart.
  key_versions integer[] not null default '{}',
  media_ids uuid[] not null default '{}',
  -- A photo that goes away once opened.
  ephemeral boolean not null default false,
  -- Written by the server, in the clear: a call that ended, someone joining a group.
  system jsonb,
  expired_at timestamptz,
  unsent_at timestamptz,
  created_at timestamptz not null default now(),
  constraint messages_client unique (sender_id, client_id),
  constraint messages_ciphertext_len check (ciphertext is null or char_length(ciphertext) between 24 and 24000),
  constraint messages_media_count check (cardinality(media_ids) <= 10)
);
create index messages_conversation_idx on public.messages (conversation_id, seq desc);
create index messages_media_idx on public.messages using gin (media_ids);

create table public.reactions (
  message_id uuid not null references public.messages (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  ciphertext text not null,
  epoch integer not null default 0,
  created_at timestamptz not null default now(),
  primary key (message_id, user_id),
  constraint reactions_len check (char_length(ciphertext) between 24 and 400)
);

-- "Delete for me".
create table public.hidden_messages (
  user_id uuid not null references public.profiles (id) on delete cascade,
  message_id uuid not null references public.messages (id) on delete cascade,
  primary key (user_id, message_id)
);

create table public.calls (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  caller_id uuid not null references public.profiles (id) on delete cascade,
  callee_id uuid not null references public.profiles (id) on delete cascade,
  video boolean not null,
  status text not null default 'ringing',
  created_at timestamptz not null default now(),
  answered_at timestamptz,
  ended_at timestamptz,
  constraint calls_status check (status in ('ringing', 'active', 'ended', 'missed', 'declined'))
);
create index calls_callee_idx on public.calls (callee_id, created_at desc);
create index calls_caller_idx on public.calls (caller_id, created_at desc);

create table public.reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid references public.profiles (id) on delete set null,
  target_user_id uuid references public.profiles (id) on delete set null,
  target_kind text not null,
  -- No foreign key: the report outlives the message and the chat.
  message_id uuid,
  conversation_id uuid,
  reason text not null,
  details text,
  -- What the reporter's phone decrypted and chose to send. The only chat content the admin ever sees.
  snapshot jsonb,
  status text not null default 'open',
  resolved_by uuid references public.profiles (id) on delete set null,
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  constraint reports_target_kind check (target_kind in ('user', 'message', 'group')),
  constraint reports_reason check (reason in ('spam', 'harassment', 'sexual', 'minor', 'violence', 'other')),
  constraint reports_details_len check (details is null or char_length(details) <= 500),
  constraint reports_snapshot_size check (snapshot is null or pg_column_size(snapshot) <= 16384),
  constraint reports_status check (status in ('open', 'actioned', 'dismissed'))
);
create index reports_open_idx on public.reports (created_at) where status = 'open';

create table public.admin_actions (
  id bigint generated always as identity primary key,
  admin_id uuid references public.profiles (id) on delete set null,
  action text not null,
  target_user_id uuid,
  report_id uuid references public.reports (id) on delete set null,
  note text,
  created_at timestamptz not null default now()
);

create table public.error_logs (
  id bigint generated always as identity primary key,
  point text not null,
  code text,
  message text not null,
  user_id uuid,
  created_at timestamptz not null default now()
);
create index error_logs_created_idx on public.error_logs (created_at);

-- Row level security on everything, with no policy.
do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;
grant usage, select on all sequences in schema public to service_role;

-- Private bucket for photos, voice notes and avatars (Supabase only).
do $$
begin
  if to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public) values ('media', 'media', false) on conflict (id) do nothing;
  end if;
end $$;
