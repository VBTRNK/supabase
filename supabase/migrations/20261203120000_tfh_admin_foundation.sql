-- TFH Admin: foundation schema, admin grants, operational tables, RLS and RPCs
-- (ADR-003, ADR-004, ADR-005, ADR-006).
-- Catalogued in VBTRNK/supabase; this file and the catalogue's copy are
-- byte-identical.
--
-- Security model:
-- - Every object in `tfh_admin` is explicitly revoked from `public`, `anon`,
--   `authenticated` and `service_role` on creation. Shared global default
--   privileges are left untouched so other tools on the shared project are
--   unaffected and nothing in `tfh_admin` is reachable through `PUBLIC`.
-- - `authenticated` receives schema USAGE, SELECT (under admin-only RLS) on
--   operational tables (not `admins`), and EXECUTE only on the allow-listed
--   functions. `anon` and `service_role` receive no grants.
-- - Admin grants follow none -> active -> revoked (final). Only `postgres`
--   can run `grant_admin` and `revoke_admin`, each writing an `audit_events`
--   row in the same transaction.
-- - `audit_events` is append-only (UPDATE and DELETE refused by trigger).
--
-- Hosted steps outside this migration (the owner):
-- - Add `tfh_admin` to the Data API's exposed schemas (keeping all existing
--   schemas in the list).
--
-- Rollback (nothing else depends on this schema yet):
--   drop schema tfh_admin cascade;

create schema tfh_admin;
revoke all on schema tfh_admin from public, anon, authenticated, service_role;
grant usage on schema tfh_admin to authenticated;

-- Internal label normalizer: trims, collapses whitespace, lower-cases.
create function tfh_admin.normalize_label(p_value text)
returns text
language sql
immutable
strict
set search_path = ''
as $$
  select pg_catalog.lower(pg_catalog.regexp_replace(pg_catalog.btrim(p_value), '\s+', ' ', 'g'));
$$;
revoke all on function tfh_admin.normalize_label(text) from public, anon, authenticated, service_role;

-- Admin grants: none -> active -> revoked (final). No FK to auth.users so
-- auth deletions or restores cannot break auditability.
create table tfh_admin.admins (
  user_id uuid primary key,
  granted_at timestamptz not null default now(),
  grant_reason text not null check (pg_catalog.char_length(pg_catalog.btrim(grant_reason)) between 3 and 500),
  revoked_at timestamptz,
  revoke_reason text,
  constraint admins_revoke_pair check (
    (revoked_at is null and revoke_reason is null)
    or (
      revoked_at is not null
      and revoke_reason is not null
      and pg_catalog.char_length(pg_catalog.btrim(revoke_reason)) between 3 and 500
    )
  ),
  constraint admins_revoke_order check (revoked_at is null or revoked_at >= granted_at)
);
alter table tfh_admin.admins enable row level security;
revoke all on table tfh_admin.admins from public, anon, authenticated, service_role;

-- Append-only non-financial audit log.
create table tfh_admin.audit_events (
  id uuid primary key default gen_random_uuid(),
  event_type text not null check (pg_catalog.char_length(pg_catalog.btrim(event_type)) between 1 and 80),
  entity_type text not null check (pg_catalog.char_length(pg_catalog.btrim(entity_type)) between 1 and 80),
  entity_id uuid,
  actor_user_id uuid,
  actor_role text not null check (pg_catalog.char_length(pg_catalog.btrim(actor_role)) between 1 and 80),
  reason text check (reason is null or pg_catalog.char_length(pg_catalog.btrim(reason)) between 1 and 500),
  details jsonb not null default '{}'::jsonb check (pg_catalog.jsonb_typeof(details) = 'object'),
  created_at timestamptz not null default now()
);
create index audit_events_created_at_idx on tfh_admin.audit_events (created_at desc);
create index audit_events_entity_idx on tfh_admin.audit_events (entity_type, entity_id);
alter table tfh_admin.audit_events enable row level security;
revoke all on table tfh_admin.audit_events from public, anon, authenticated, service_role;

create function tfh_admin.prevent_audit_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'audit_events is append-only' using errcode = '42501';
end;
$$;
revoke all on function tfh_admin.prevent_audit_mutation() from public, anon, authenticated, service_role;

create trigger audit_events_append_only
before update or delete on tfh_admin.audit_events
for each row execute function tfh_admin.prevent_audit_mutation();

-- Live admin check: reads `tfh_admin.admins` on every call so revocation takes
-- effect immediately on the next request. Fails closed when unauthenticated.
create function tfh_admin.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    exists (
      select 1
      from tfh_admin.admins as a
      where a.user_id = auth.uid()
        and a.revoked_at is null
    ),
    false
  );
$$;
revoke all on function tfh_admin.is_admin() from public, anon, authenticated, service_role;
grant execute on function tfh_admin.is_admin() to authenticated;

-- Internal guard used by every admin RPC. Returns the authenticated actor ID
-- or raises 42501.
create function tfh_admin.require_admin()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null or not tfh_admin.is_admin() then
    raise exception 'admin access required' using errcode = '42501';
  end if;
  return v_uid;
end;
$$;
revoke all on function tfh_admin.require_admin() from public, anon, authenticated, service_role;

-- Returns only the caller's own access status, never another user's state or
-- internal grant/revoke reasons.
create function tfh_admin.my_access()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_row tfh_admin.admins%rowtype;
begin
  if v_uid is null then
    return pg_catalog.jsonb_build_object(
      'status', 'unauthenticated',
      'granted', false,
      'granted_at', null,
      'revoked_at', null
    );
  end if;

  select *
  into v_row
  from tfh_admin.admins as a
  where a.user_id = v_uid;

  if not found then
    return pg_catalog.jsonb_build_object(
      'status', 'none',
      'granted', false,
      'granted_at', null,
      'revoked_at', null
    );
  end if;

  if v_row.revoked_at is not null then
    return pg_catalog.jsonb_build_object(
      'status', 'revoked',
      'granted', false,
      'granted_at', v_row.granted_at,
      'revoked_at', v_row.revoked_at
    );
  end if;

  return pg_catalog.jsonb_build_object(
    'status', 'active',
    'granted', true,
    'granted_at', v_row.granted_at,
    'revoked_at', null
  );
end;
$$;
revoke all on function tfh_admin.my_access() from public, anon, authenticated, service_role;
grant execute on function tfh_admin.my_access() to authenticated;

-- Owner-only grant management (run as `postgres` in the SQL editor).
create function tfh_admin.grant_admin(p_user_id uuid, p_reason text)
returns tfh_admin.admins
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_row tfh_admin.admins%rowtype;
begin
  if p_user_id is null then
    raise exception 'user_id is required' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_reason) < 3 or pg_catalog.char_length(v_reason) > 500 then
    raise exception 'grant reason must be 3 to 500 characters' using errcode = '22023';
  end if;
  if not exists (select 1 from auth.users as u where u.id = p_user_id) then
    raise exception 'unknown auth user' using errcode = '22023';
  end if;
  if exists (select 1 from tfh_admin.admins as a where a.user_id = p_user_id) then
    raise exception 'admin grant already exists or was revoked' using errcode = '23505';
  end if;

  insert into tfh_admin.admins (user_id, grant_reason)
  values (p_user_id, v_reason)
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    reason,
    details
  ) values (
    'admin_granted',
    'admin',
    p_user_id,
    null,
    session_user,
    v_reason,
    pg_catalog.jsonb_build_object('granted_at', v_row.granted_at)
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.grant_admin(uuid, text) from public, anon, authenticated, service_role;

create function tfh_admin.revoke_admin(p_user_id uuid, p_reason text)
returns tfh_admin.admins
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_row tfh_admin.admins%rowtype;
begin
  if p_user_id is null then
    raise exception 'user_id is required' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_reason) < 3 or pg_catalog.char_length(v_reason) > 500 then
    raise exception 'revoke reason must be 3 to 500 characters' using errcode = '22023';
  end if;

  update tfh_admin.admins
  set revoked_at = now(),
      revoke_reason = v_reason
  where user_id = p_user_id
    and revoked_at is null
  returning * into v_row;

  if not found then
    raise exception 'no active admin grant for user' using errcode = '22023';
  end if;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    reason,
    details
  ) values (
    'admin_revoked',
    'admin',
    p_user_id,
    null,
    session_user,
    v_reason,
    pg_catalog.jsonb_build_object('revoked_at', v_row.revoked_at)
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.revoke_admin(uuid, text) from public, anon, authenticated, service_role;

-- Singleton operational defaults (ADR-005, ADR-006).
create table tfh_admin.settings (
  id boolean primary key default true check (id = true),
  default_fee_cents integer not null check (default_fee_cents between 1 and 100000),
  monday_capacity integer not null check (monday_capacity between 1 and 200),
  friday_capacity integer not null check (friday_capacity between 1 and 200),
  friday_capacity_provisional boolean not null default true,
  timezone text not null check (pg_catalog.char_length(pg_catalog.btrim(timezone)) between 1 and 64),
  payment_url text check (
    payment_url is null
    or (
      pg_catalog.char_length(payment_url) <= 2048
      and payment_url ~ '^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(:[0-9]{1,5})?(/[^\s[:cntrl:]]*)?$'
      and payment_url !~ '[[:cntrl:]]'
    )
  ),
  updated_at timestamptz not null default now(),
  updated_by uuid
);
alter table tfh_admin.settings enable row level security;
revoke all on table tfh_admin.settings from public, anon, authenticated, service_role;
grant select on table tfh_admin.settings to authenticated;
create policy settings_admin_select
  on tfh_admin.settings
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

insert into tfh_admin.settings (
  id,
  default_fee_cents,
  monday_capacity,
  friday_capacity,
  friday_capacity_provisional,
  timezone,
  payment_url
) values (
  true,
  300,
  18,
  30,
  true,
  'Europe/Amsterdam',
  null
);

-- Players directory (no auth accounts; independent of every other VibeTrunk tool).
create table tfh_admin.players (
  id uuid primary key default gen_random_uuid(),
  display_name text not null check (
    pg_catalog.char_length(pg_catalog.btrim(display_name)) between 1 and 120
    and display_name = pg_catalog.regexp_replace(pg_catalog.btrim(display_name), '\s+', ' ', 'g')
    and display_name !~ '[[:cntrl:]]'
  ),
  normalized_name text not null unique check (
    normalized_name = tfh_admin.normalize_label(display_name)
    and pg_catalog.char_length(normalized_name) between 1 and 120
  ),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  created_by uuid not null,
  updated_at timestamptz not null default now(),
  updated_by uuid not null
);
alter table tfh_admin.players enable row level security;
revoke all on table tfh_admin.players from public, anon, authenticated, service_role;
grant select on table tfh_admin.players to authenticated;
create policy players_admin_select
  on tfh_admin.players
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Player aliases: normalized and unique across all aliases.
create table tfh_admin.player_aliases (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references tfh_admin.players(id) on delete restrict,
  alias text not null check (
    pg_catalog.char_length(pg_catalog.btrim(alias)) between 1 and 120
    and alias = pg_catalog.regexp_replace(pg_catalog.btrim(alias), '\s+', ' ', 'g')
    and alias !~ '[[:cntrl:]]'
  ),
  normalized_alias text not null unique check (
    normalized_alias = tfh_admin.normalize_label(alias)
    and pg_catalog.char_length(normalized_alias) between 1 and 120
  ),
  created_at timestamptz not null default now(),
  created_by uuid not null
);
create index player_aliases_player_id_idx on tfh_admin.player_aliases (player_id);
alter table tfh_admin.player_aliases enable row level security;
revoke all on table tfh_admin.player_aliases from public, anon, authenticated, service_role;
grant select on table tfh_admin.player_aliases to authenticated;
create policy player_aliases_admin_select
  on tfh_admin.player_aliases
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Dated sessions with fee and capacity snapshots (one session per date).
create table tfh_admin.sessions (
  id uuid primary key default gen_random_uuid(),
  session_date date not null unique,
  day_type text not null check (
    (extract(isodow from session_date) = 1 and day_type = 'monday')
    or (extract(isodow from session_date) = 5 and day_type = 'friday')
    or (extract(isodow from session_date) not in (1, 5) and day_type = 'other')
  ),
  fee_cents integer not null check (fee_cents between 1 and 100000),
  capacity integer not null check (capacity between 1 and 200),
  capacity_provisional boolean not null default false,
  status text not null default 'draft' check (status in ('draft', 'confirmed', 'cancelled')),
  created_at timestamptz not null default now(),
  created_by uuid not null,
  updated_at timestamptz not null default now(),
  updated_by uuid not null
);
create index sessions_date_desc_idx on tfh_admin.sessions (session_date desc);
alter table tfh_admin.sessions enable row level security;
revoke all on table tfh_admin.sessions from public, anon, authenticated, service_role;
grant select on table tfh_admin.sessions to authenticated;
create policy sessions_admin_select
  on tfh_admin.sessions
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Grant SELECT on audit_events to authenticated under admin-only RLS.
grant select on table tfh_admin.audit_events to authenticated;
create policy audit_events_admin_select
  on tfh_admin.audit_events
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Admin RPC: create a dated session, snapshotting default fee and capacity.
create function tfh_admin.create_session(
  p_session_date date,
  p_fee_cents integer default null,
  p_capacity integer default null
)
returns tfh_admin.sessions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_settings tfh_admin.settings%rowtype;
  v_isodow integer;
  v_day_type text;
  v_fee_cents integer;
  v_capacity integer;
  v_provisional boolean;
  v_row tfh_admin.sessions%rowtype;
begin
  if p_session_date is null then
    raise exception 'session_date is required' using errcode = '22023';
  end if;

  select * into v_settings from tfh_admin.settings where id = true;
  if not found then
    raise exception 'settings row missing' using errcode = 'P0001';
  end if;

  v_isodow := extract(isodow from p_session_date)::integer;
  if v_isodow = 1 then
    v_day_type := 'monday';
  elsif v_isodow = 5 then
    v_day_type := 'friday';
  else
    v_day_type := 'other';
  end if;

  v_fee_cents := coalesce(p_fee_cents, v_settings.default_fee_cents);
  if v_fee_cents < 1 or v_fee_cents > 100000 then
    raise exception 'fee_cents must be between 1 and 100000' using errcode = '22023';
  end if;

  if p_capacity is not null then
    v_capacity := p_capacity;
    v_provisional := false;
  elsif v_day_type = 'friday' then
    v_capacity := v_settings.friday_capacity;
    v_provisional := v_settings.friday_capacity_provisional;
  else
    v_capacity := v_settings.monday_capacity;
    v_provisional := false;
  end if;

  if v_capacity < 1 or v_capacity > 200 then
    raise exception 'capacity must be between 1 and 200' using errcode = '22023';
  end if;

  insert into tfh_admin.sessions (
    session_date,
    day_type,
    fee_cents,
    capacity,
    capacity_provisional,
    created_by,
    updated_by
  ) values (
    p_session_date,
    v_day_type,
    v_fee_cents,
    v_capacity,
    v_provisional,
    v_actor,
    v_actor
  )
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'session_created',
    'session',
    v_row.id,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object(
      'session_date', v_row.session_date,
      'day_type', v_row.day_type,
      'fee_cents', v_row.fee_cents,
      'capacity', v_row.capacity,
      'capacity_provisional', v_row.capacity_provisional
    )
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.create_session(date, integer, integer) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.create_session(date, integer, integer) to authenticated;

-- Admin RPC: create a player.
create function tfh_admin.create_player(p_display_name text)
returns tfh_admin.players
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_display text := pg_catalog.regexp_replace(pg_catalog.btrim(coalesce(p_display_name, '')), '\s+', ' ', 'g');
  v_norm text;
  v_row tfh_admin.players%rowtype;
begin
  if pg_catalog.char_length(v_display) < 1 or pg_catalog.char_length(v_display) > 120 or v_display ~ '[[:cntrl:]]' then
    raise exception 'display_name must be 1 to 120 printable characters' using errcode = '22023';
  end if;

  v_norm := tfh_admin.normalize_label(v_display);

  insert into tfh_admin.players (
    display_name,
    normalized_name,
    created_by,
    updated_by
  ) values (
    v_display,
    v_norm,
    v_actor,
    v_actor
  )
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'player_created',
    'player',
    v_row.id,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object('display_name', v_row.display_name)
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.create_player(text) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.create_player(text) to authenticated;

-- Admin RPC: rename an existing player.
create function tfh_admin.rename_player(p_player_id uuid, p_display_name text)
returns tfh_admin.players
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_display text := pg_catalog.regexp_replace(pg_catalog.btrim(coalesce(p_display_name, '')), '\s+', ' ', 'g');
  v_norm text;
  v_existing tfh_admin.players%rowtype;
  v_row tfh_admin.players%rowtype;
begin
  if p_player_id is null then
    raise exception 'player_id is required' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_display) < 1 or pg_catalog.char_length(v_display) > 120 or v_display ~ '[[:cntrl:]]' then
    raise exception 'display_name must be 1 to 120 printable characters' using errcode = '22023';
  end if;

  select *
  into v_existing
  from tfh_admin.players as p
  where p.id = p_player_id
  for update;

  if not found then
    raise exception 'player not found' using errcode = '22023';
  end if;

  v_norm := tfh_admin.normalize_label(v_display);

  update tfh_admin.players
  set display_name = v_display,
      normalized_name = v_norm,
      updated_at = now(),
      updated_by = v_actor
  where id = p_player_id
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'player_renamed',
    'player',
    v_row.id,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object(
      'before_display_name', v_existing.display_name,
      'after_display_name', v_row.display_name
    )
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.rename_player(uuid, text) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.rename_player(uuid, text) to authenticated;

-- Admin RPC: add an alias to a player.
create function tfh_admin.add_player_alias(p_player_id uuid, p_alias text)
returns tfh_admin.player_aliases
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_alias text := pg_catalog.regexp_replace(pg_catalog.btrim(coalesce(p_alias, '')), '\s+', ' ', 'g');
  v_norm text;
  v_row tfh_admin.player_aliases%rowtype;
begin
  if p_player_id is null then
    raise exception 'player_id is required' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_alias) < 1 or pg_catalog.char_length(v_alias) > 120 or v_alias ~ '[[:cntrl:]]' then
    raise exception 'alias must be 1 to 120 printable characters' using errcode = '22023';
  end if;
  if not exists (select 1 from tfh_admin.players as p where p.id = p_player_id) then
    raise exception 'player not found' using errcode = '22023';
  end if;

  v_norm := tfh_admin.normalize_label(v_alias);

  insert into tfh_admin.player_aliases (
    player_id,
    alias,
    normalized_alias,
    created_by
  ) values (
    p_player_id,
    v_alias,
    v_norm,
    v_actor
  )
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'player_alias_added',
    'player_alias',
    v_row.id,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object(
      'player_id', v_row.player_id,
      'alias', v_row.alias
    )
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.add_player_alias(uuid, text) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.add_player_alias(uuid, text) to authenticated;

-- Admin RPC: remove a player alias.
create function tfh_admin.remove_player_alias(p_alias_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_deleted tfh_admin.player_aliases%rowtype;
begin
  if p_alias_id is null then
    raise exception 'alias_id is required' using errcode = '22023';
  end if;

  delete from tfh_admin.player_aliases
  where id = p_alias_id
  returning * into v_deleted;

  if not found then
    raise exception 'alias not found' using errcode = '22023';
  end if;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'player_alias_removed',
    'player_alias',
    v_deleted.id,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object(
      'player_id', v_deleted.player_id,
      'alias', v_deleted.alias
    )
  );

  return v_deleted.id;
end;
$$;
revoke all on function tfh_admin.remove_player_alias(uuid) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.remove_player_alias(uuid) to authenticated;

-- Admin RPC: update singleton operational defaults.
create function tfh_admin.update_settings(
  p_default_fee_cents integer,
  p_monday_capacity integer,
  p_friday_capacity integer,
  p_friday_capacity_provisional boolean,
  p_timezone text,
  p_payment_url text default null
)
returns tfh_admin.settings
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_timezone text := pg_catalog.btrim(coalesce(p_timezone, ''));
  v_payment_url text := nullif(pg_catalog.btrim(coalesce(p_payment_url, '')), '');
  v_existing tfh_admin.settings%rowtype;
  v_row tfh_admin.settings%rowtype;
begin
  if p_default_fee_cents is null or p_default_fee_cents < 1 or p_default_fee_cents > 100000 then
    raise exception 'default_fee_cents must be between 1 and 100000' using errcode = '22023';
  end if;
  if p_monday_capacity is null or p_monday_capacity < 1 or p_monday_capacity > 200 then
    raise exception 'monday_capacity must be between 1 and 200' using errcode = '22023';
  end if;
  if p_friday_capacity is null or p_friday_capacity < 1 or p_friday_capacity > 200 then
    raise exception 'friday_capacity must be between 1 and 200' using errcode = '22023';
  end if;
  if p_friday_capacity_provisional is null then
    raise exception 'friday_capacity_provisional is required' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_timezone) < 1
     or pg_catalog.char_length(v_timezone) > 64
     or not exists (select 1 from pg_catalog.pg_timezone_names as tz where tz.name = v_timezone) then
    raise exception 'invalid timezone' using errcode = '22023';
  end if;
  if v_payment_url is not null and (
    pg_catalog.char_length(v_payment_url) > 2048
    or v_payment_url !~ '^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(:[0-9]{1,5})?(/[^\s[:cntrl:]]*)?$'
    or v_payment_url ~ '[[:cntrl:]]'
  ) then
    raise exception 'payment_url must be a valid https URL' using errcode = '22023';
  end if;

  select * into v_existing from tfh_admin.settings where id = true for update;
  if not found then
    raise exception 'settings row missing' using errcode = 'P0001';
  end if;

  update tfh_admin.settings
  set default_fee_cents = p_default_fee_cents,
      monday_capacity = p_monday_capacity,
      friday_capacity = p_friday_capacity,
      friday_capacity_provisional = p_friday_capacity_provisional,
      timezone = v_timezone,
      payment_url = v_payment_url,
      updated_at = now(),
      updated_by = v_actor
  where id = true
  returning * into v_row;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    details
  ) values (
    'settings_updated',
    'settings',
    null,
    v_actor,
    'authenticated',
    pg_catalog.jsonb_build_object(
      'before', pg_catalog.jsonb_build_object(
        'default_fee_cents', v_existing.default_fee_cents,
        'monday_capacity', v_existing.monday_capacity,
        'friday_capacity', v_existing.friday_capacity,
        'friday_capacity_provisional', v_existing.friday_capacity_provisional,
        'timezone', v_existing.timezone,
        'payment_url', v_existing.payment_url
      ),
      'after', pg_catalog.jsonb_build_object(
        'default_fee_cents', v_row.default_fee_cents,
        'monday_capacity', v_row.monday_capacity,
        'friday_capacity', v_row.friday_capacity,
        'friday_capacity_provisional', v_row.friday_capacity_provisional,
        'timezone', v_row.timezone,
        'payment_url', v_row.payment_url
      )
    )
  );

  return v_row;
end;
$$;
revoke all on function tfh_admin.update_settings(integer, integer, integer, boolean, text, text) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.update_settings(integer, integer, integer, boolean, text, text) to authenticated;
