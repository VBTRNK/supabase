-- TFH Admin: roster registrations, append-only financial ledger (charges and
-- charge reversals), summary aggregation RPC, and transactional row-locked
-- roster RPCs with optimistic concurrency and Amsterdam session-date guards
-- (ADR-003, ADR-004, ADR-006; S3).
-- Catalogued in VBTRNK/supabase; this file and the catalogue's copy are
-- byte-identical.
--
-- Security & financial invariants:
-- - Every new table and function is explicitly revoked from `public`, `anon`,
--   `authenticated` and `service_role` on creation. `authenticated` receives
--   only `SELECT` under admin-only RLS on `registrations` and `ledger_entries`
--   and `EXECUTE` on `confirm_roster`, `correct_registration` and
--   `list_sessions_summary`.
-- - `ledger_entries` is append-only: no app role has INSERT/UPDATE/DELETE/
--   TRUNCATE, and triggers refuse UPDATE, DELETE and TRUNCATE even for owner
--   roles.
-- - Money is integer euro cents; charges are negative (`-fee_cents`) and charge
--   reversals are positive (`+fee_cents`). At most one active (unreversed)
--   charge per registration is enforced both under session row locks in RPCs
--   and in the BEFORE INSERT trigger on `ledger_entries`, while permitting a
--   new charge after a reversal (A11).
-- - `confirm_roster` and `correct_registration` serialize on the target
--   `sessions` row (`FOR UPDATE`), deduplicate retries by `operation_id` first,
--   reject confirming/charging future sessions (using the configured
--   Europe/Amsterdam date), verify `sessions.roster_version` against the
--   previewed version, and never remove existing registrations omitted from a
--   payload.
--
-- Rollback (only before any live financial records exist):
--   drop function tfh_admin.list_sessions_summary(integer);
--   drop function tfh_admin.correct_registration(uuid, uuid, text, text, uuid, integer);
--   drop function tfh_admin.confirm_roster(uuid, uuid, jsonb, integer, text);
--   drop table tfh_admin.ledger_entries;
--   drop table tfh_admin.registrations;
--   drop function tfh_admin.validate_ledger_entry_insert();
--   drop function tfh_admin.prevent_ledger_mutation();
--   drop index tfh_admin.audit_events_operation_id_uidx;
--   alter table tfh_admin.audit_events drop column operation_id;
--   alter table tfh_admin.sessions drop column roster_version;

-- Monotonic version incremented under the session row lock whenever the
-- session's confirmed/waitlisted/withdrawn roster or charges change, so a
-- stale preview from another tab cannot silently overwrite a newer change.
alter table tfh_admin.sessions
  add column roster_version integer not null default 0 check (roster_version >= 0);

-- Optional unique operation identifier on audit_events so transactional RPCs
-- deduplicate retried operations (including zero-charge confirmations) safely.
alter table tfh_admin.audit_events
  add column operation_id uuid;

create unique index audit_events_operation_id_uidx
  on tfh_admin.audit_events (operation_id)
  where operation_id is not null;

-- Session registrations: one row per (session, player).
create table tfh_admin.registrations (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references tfh_admin.sessions(id) on delete restrict,
  player_id uuid not null references tfh_admin.players(id) on delete restrict,
  status text not null check (status in ('confirmed', 'waitlisted', 'withdrawn')),
  waitlist_position integer check (
    waitlist_position is null
    or (status = 'waitlisted' and waitlist_position between 1 and 500)
  ),
  created_at timestamptz not null default now(),
  created_by uuid not null,
  updated_at timestamptz not null default now(),
  updated_by uuid not null,
  constraint registrations_session_player_unique unique (session_id, player_id)
);

create index registrations_session_id_idx on tfh_admin.registrations (session_id);
create index registrations_player_id_idx on tfh_admin.registrations (player_id);

alter table tfh_admin.registrations enable row level security;
revoke all on table tfh_admin.registrations from public, anon, authenticated, service_role;
grant select on table tfh_admin.registrations to authenticated;
create policy registrations_admin_select
  on tfh_admin.registrations
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Append-only signed financial ledger (charges and charge reversals in S3;
-- payments, payment reversals, refunds and adjustments extend this table in S5).
create table tfh_admin.ledger_entries (
  id uuid primary key default gen_random_uuid(),
  player_id uuid not null references tfh_admin.players(id) on delete restrict,
  session_id uuid references tfh_admin.sessions(id) on delete restrict,
  registration_id uuid references tfh_admin.registrations(id) on delete restrict,
  entry_type text not null check (entry_type in ('charge', 'charge_reversal')),
  amount_cents integer not null check (amount_cents <> 0),
  source text not null check (source in ('roster')),
  reversal_of_id uuid unique references tfh_admin.ledger_entries(id) on delete restrict,
  operation_id text not null unique check (
    pg_catalog.char_length(pg_catalog.btrim(operation_id)) between 1 and 160
  ),
  note text check (
    note is null
    or pg_catalog.char_length(pg_catalog.btrim(note)) between 1 and 500
  ),
  created_at timestamptz not null default now(),
  created_by uuid not null,
  constraint ledger_entries_sign_check check (
    (entry_type = 'charge' and amount_cents < 0)
    or (entry_type = 'charge_reversal' and amount_cents > 0)
  ),
  constraint ledger_entries_charge_links check (
    (
      entry_type = 'charge'
      and session_id is not null
      and registration_id is not null
      and reversal_of_id is null
      and source = 'roster'
    )
    or (
      entry_type = 'charge_reversal'
      and session_id is not null
      and registration_id is not null
      and reversal_of_id is not null
      and source = 'roster'
      and note is not null
      and pg_catalog.char_length(pg_catalog.btrim(note)) between 3 and 500
    )
  )
);

create index ledger_entries_player_created_idx
  on tfh_admin.ledger_entries (player_id, created_at desc, id desc);
create index ledger_entries_session_created_idx
  on tfh_admin.ledger_entries (session_id, created_at desc, id desc);
create index ledger_entries_registration_idx
  on tfh_admin.ledger_entries (registration_id, created_at desc, id desc);

alter table tfh_admin.ledger_entries enable row level security;
revoke all on table tfh_admin.ledger_entries from public, anon, authenticated, service_role;
grant select on table tfh_admin.ledger_entries to authenticated;
create policy ledger_entries_admin_select
  on tfh_admin.ledger_entries
  for select
  to authenticated
  using ((select tfh_admin.is_admin()));

-- Refuse UPDATE, DELETE and TRUNCATE on ledger_entries for every role.
create function tfh_admin.prevent_ledger_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'ledger_entries is append-only' using errcode = '42501';
end;
$$;
revoke all on function tfh_admin.prevent_ledger_mutation() from public, anon, authenticated, service_role;

create trigger ledger_entries_append_only_row
  before update or delete on tfh_admin.ledger_entries
  for each row execute function tfh_admin.prevent_ledger_mutation();

create trigger ledger_entries_append_only_truncate
  before truncate on tfh_admin.ledger_entries
  for each statement execute function tfh_admin.prevent_ledger_mutation();

-- Enforce cross-entity integrity, single active charge per registration, and
-- exact reversal matching at insert time.
create function tfh_admin.validate_ledger_entry_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_reg tfh_admin.registrations%rowtype;
  v_orig tfh_admin.ledger_entries%rowtype;
begin
  if new.registration_id is not null then
    select *
    into v_reg
    from tfh_admin.registrations as r
    where r.id = new.registration_id
    for update;

    if not found then
      raise exception 'registration not found for ledger entry' using errcode = '23503';
    end if;

    if v_reg.session_id <> new.session_id or v_reg.player_id <> new.player_id then
      raise exception 'ledger entry registration mismatch' using errcode = '22023';
    end if;
  end if;

  if new.entry_type = 'charge' then
    if exists (
      select 1
      from tfh_admin.ledger_entries as c
      where c.registration_id = new.registration_id
        and c.entry_type = 'charge'
        and not exists (
          select 1
          from tfh_admin.ledger_entries as rev
          where rev.reversal_of_id = c.id
        )
    ) then
      raise exception 'registration already has an active charge' using errcode = '23505';
    end if;
  elsif new.entry_type = 'charge_reversal' then
    select *
    into v_orig
    from tfh_admin.ledger_entries as orig
    where orig.id = new.reversal_of_id
    for update;

    if not found then
      raise exception 'original charge not found for reversal' using errcode = '23503';
    end if;

    if v_orig.entry_type <> 'charge' then
      raise exception 'charge_reversal must reference a charge entry' using errcode = '22023';
    end if;

    if v_orig.player_id <> new.player_id
       or v_orig.session_id <> new.session_id
       or v_orig.registration_id <> new.registration_id then
      raise exception 'charge_reversal entity links must match original charge' using errcode = '22023';
    end if;

    if new.amount_cents <> -v_orig.amount_cents then
      raise exception 'charge_reversal amount must negate original charge' using errcode = '22023';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function tfh_admin.validate_ledger_entry_insert() from public, anon, authenticated, service_role;

create trigger ledger_entries_validate_insert
  before insert on tfh_admin.ledger_entries
  for each row execute function tfh_admin.validate_ledger_entry_insert();

-- Admin RPC: atomically confirm or update a reviewed session roster with row
-- locking, operation-ID idempotency, Amsterdam session-date enforcement
-- (ADR-006), and optimistic concurrency on `sessions.roster_version`. Existing
-- registrations omitted from `p_entries` are left untouched.
create function tfh_admin.confirm_roster(
  p_session_id uuid,
  p_operation_id uuid,
  p_entries jsonb,
  p_expected_roster_version integer,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason, '')), '');
  v_session tfh_admin.sessions%rowtype;
  v_was_draft boolean;
  v_timezone text;
  v_today_local date;
  v_existing_audit tfh_admin.audit_events%rowtype;
  v_item record;
  v_player_id_text text;
  v_player_id uuid;
  v_status text;
  v_waitlist_pos integer;
  v_effective_waitlist_pos integer;
  v_item_reason text;
  v_effective_reason text;
  v_reg tfh_admin.registrations%rowtype;
  v_has_reg boolean;
  v_old_status text;
  v_old_waitlist_pos integer;
  v_active_charge tfh_admin.ledger_entries%rowtype;
  v_has_active_charge boolean;
  v_status_changed boolean;
  v_pos_changed boolean;
  v_charges_created integer := 0;
  v_charges_reversed integer := 0;
  v_registrations_changed integer := 0;
  v_changes jsonb := '[]'::jsonb;
  v_confirmed_count integer;
  v_waitlisted_count integer;
  v_withdrawn_count integer;
  v_net_charges_cents integer;
begin
  if p_session_id is null then
    raise exception 'session_id is required' using errcode = '22023';
  end if;
  if p_operation_id is null then
    raise exception 'operation_id is required' using errcode = '22023';
  end if;
  if p_entries is null or pg_catalog.jsonb_typeof(p_entries) <> 'array' then
    raise exception 'entries must be a JSON array' using errcode = '22023';
  end if;
  if p_expected_roster_version is null or p_expected_roster_version < 0 then
    raise exception 'expected_roster_version must be a non-negative integer' using errcode = '22023';
  end if;
  if v_reason is not null and (pg_catalog.char_length(v_reason) < 3 or pg_catalog.char_length(v_reason) > 500) then
    raise exception 'reason must be 3 to 500 characters' using errcode = '22023';
  end if;

  -- Serialize all roster mutations for this session on the session row.
  select *
  into v_session
  from tfh_admin.sessions as s
  where s.id = p_session_id
  for update;

  if not found then
    raise exception 'session not found' using errcode = '22023';
  end if;
  if v_session.status = 'cancelled' then
    raise exception 'cannot confirm roster for a cancelled session' using errcode = '22023';
  end if;

  -- Idempotent replay check runs BEFORE roster_version validation so a delayed
  -- retry of an already-applied operation_id remains a safe no-op even after
  -- later corrections bump roster_version.
  select *
  into v_existing_audit
  from tfh_admin.audit_events as ae
  where ae.operation_id = p_operation_id;

  if found then
    if v_existing_audit.entity_type = 'session'
       and v_existing_audit.entity_id = p_session_id
       and v_existing_audit.event_type = 'roster_confirmed' then
      select
        count(*) filter (where r.status = 'confirmed')::integer,
        count(*) filter (where r.status = 'waitlisted')::integer,
        count(*) filter (where r.status = 'withdrawn')::integer
      into v_confirmed_count, v_waitlisted_count, v_withdrawn_count
      from tfh_admin.registrations as r
      where r.session_id = p_session_id;

      select coalesce(-sum(l.amount_cents), 0)::integer
      into v_net_charges_cents
      from tfh_admin.ledger_entries as l
      where l.session_id = p_session_id
        and l.entry_type in ('charge', 'charge_reversal');

      return pg_catalog.jsonb_build_object(
        'already_applied', true,
        'operation_id', p_operation_id,
        'session_id', p_session_id,
        'session_status', v_session.status,
        'roster_version', v_session.roster_version,
        'confirmed_count', v_confirmed_count,
        'waitlisted_count', v_waitlisted_count,
        'withdrawn_count', v_withdrawn_count,
        'charges_created', 0,
        'charges_reversed', 0,
        'registrations_changed', 0,
        'net_charges_cents', v_net_charges_cents
      );
    end if;

    raise exception 'operation_id already used' using errcode = '23505';
  end if;

  -- ADR-006: future drafts remain available for planning, never confirmed or
  -- charged before the session date in the configured timezone (Europe/Amsterdam).
  select coalesce(st.timezone, 'Europe/Amsterdam')
  into v_timezone
  from tfh_admin.settings as st
  where st.id = true;

  v_today_local := (now() at time zone coalesce(v_timezone, 'Europe/Amsterdam'))::date;
  if v_session.session_date > v_today_local then
    raise exception 'cannot confirm or charge a session before its session date' using errcode = '22023';
  end if;

  -- Reject stale previews whose reviewed state has been superseded by another
  -- tab or concurrent confirmation.
  if v_session.roster_version <> p_expected_roster_version then
    raise exception 'roster changed since preview; refresh and review again' using errcode = '40001';
  end if;

  if v_session.status = 'draft' and pg_catalog.jsonb_array_length(p_entries) = 0 then
    raise exception 'at least one roster entry is required to confirm a draft session' using errcode = '22023';
  end if;

  -- Pass 1: validate structure and values of every item in p_entries.
  for v_item in
    select elem
    from pg_catalog.jsonb_array_elements(p_entries) as elem
  loop
    if pg_catalog.jsonb_typeof(v_item.elem) <> 'object' then
      raise exception 'each roster entry must be an object' using errcode = '22023';
    end if;

    v_player_id_text := pg_catalog.btrim(coalesce(v_item.elem ->> 'player_id', ''));
    if v_player_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'invalid player_id in roster entries' using errcode = '22023';
    end if;
    v_player_id := v_player_id_text::uuid;

    if not exists (select 1 from tfh_admin.players as p where p.id = v_player_id) then
      raise exception 'player not found' using errcode = '22023';
    end if;

    v_status := coalesce(v_item.elem ->> 'status', '');
    if v_status not in ('confirmed', 'waitlisted', 'withdrawn') then
      raise exception 'invalid registration status' using errcode = '22023';
    end if;

    if v_item.elem ? 'waitlist_position' and v_item.elem -> 'waitlist_position' <> 'null'::jsonb then
      if pg_catalog.jsonb_typeof(v_item.elem -> 'waitlist_position') <> 'number'
         or (v_item.elem ->> 'waitlist_position') !~ '^\d+$' then
        raise exception 'waitlist_position must be a positive integer' using errcode = '22023';
      end if;
      v_waitlist_pos := (v_item.elem ->> 'waitlist_position')::integer;
      if v_status <> 'waitlisted' or v_waitlist_pos < 1 or v_waitlist_pos > 500 then
        raise exception 'waitlist_position is valid only for waitlisted entries (1 to 500)' using errcode = '22023';
      end if;
    end if;

    if v_item.elem ? 'reason' and v_item.elem -> 'reason' <> 'null'::jsonb then
      v_item_reason := nullif(pg_catalog.btrim(coalesce(v_item.elem ->> 'reason', '')), '');
      if v_item_reason is not null
         and (pg_catalog.char_length(v_item_reason) < 3 or pg_catalog.char_length(v_item_reason) > 500) then
        raise exception 'entry reason must be 3 to 500 characters' using errcode = '22023';
      end if;
    end if;
  end loop;

  -- Reject duplicate player_id inside the same payload.
  if exists (
    select 1
    from pg_catalog.jsonb_array_elements(p_entries) as elem
    group by (elem ->> 'player_id')::uuid
    having count(*) > 1
  ) then
    raise exception 'duplicate player_id in roster entries' using errcode = '22023';
  end if;

  v_was_draft := (v_session.status = 'draft');

  -- Pass 2: apply explicit entries (including explicitly ranked reserves and
  -- status changes) BEFORE automatic waitlist placements (`waitlist_position`
  -- null), ordered deterministically by player_id within each group, so
  -- automatic placement always appends after all explicit reserves in the same
  -- reimport (e.g. R2, R5 + omitted moved to waitlist -> R2, R5, R6).
  for v_item in
    select
      (elem ->> 'player_id')::uuid as player_id,
      elem ->> 'status' as status,
      case
        when elem ? 'waitlist_position' and elem -> 'waitlist_position' <> 'null'::jsonb
        then (elem ->> 'waitlist_position')::integer
        else null
      end as waitlist_position,
      nullif(pg_catalog.btrim(coalesce(elem ->> 'reason', '')), '') as item_reason
    from pg_catalog.jsonb_array_elements(p_entries) as elem
    order by
      case
        when (elem ->> 'status') = 'waitlisted'
             and (not (elem ? 'waitlist_position') or elem -> 'waitlist_position' = 'null'::jsonb)
        then 1
        else 0
      end asc,
      (elem ->> 'player_id')::uuid asc
  loop
    v_player_id := v_item.player_id;
    v_status := v_item.status;
    v_waitlist_pos := v_item.waitlist_position;
    v_effective_reason := coalesce(v_item.item_reason, v_reason);

    select *
    into v_reg
    from tfh_admin.registrations as r
    where r.session_id = p_session_id
      and r.player_id = v_player_id
    for update;
    v_has_reg := found;

    v_has_active_charge := false;
    if v_has_reg then
      select c.*
      into v_active_charge
      from tfh_admin.ledger_entries as c
      where c.registration_id = v_reg.id
        and c.entry_type = 'charge'
        and not exists (
          select 1
          from tfh_admin.ledger_entries as rev
          where rev.reversal_of_id = c.id
        )
      limit 1;
      v_has_active_charge := found;
    end if;

    if v_status = 'waitlisted' then
      if v_waitlist_pos is not null then
        v_effective_waitlist_pos := v_waitlist_pos;
      elsif v_has_reg and v_reg.status = 'waitlisted' and v_reg.waitlist_position is not null then
        v_effective_waitlist_pos := v_reg.waitlist_position;
      else
        select greatest(coalesce(max(r.waitlist_position), 0), count(*)::integer) + 1
        into v_effective_waitlist_pos
        from tfh_admin.registrations as r
        where r.session_id = p_session_id
          and r.status = 'waitlisted'
          and r.player_id <> v_player_id;

        if v_effective_waitlist_pos > 500 then
          raise exception 'waiting list position limit exceeded' using errcode = '22023';
        end if;
      end if;
    else
      v_effective_waitlist_pos := null;
    end if;

    if not v_has_reg then
      if v_session.status = 'confirmed' and v_effective_reason is null then
        raise exception 'reason is required for changes to a confirmed session' using errcode = '22023';
      end if;

      insert into tfh_admin.registrations (
        session_id,
        player_id,
        status,
        waitlist_position,
        created_by,
        updated_by
      ) values (
        p_session_id,
        v_player_id,
        v_status,
        v_effective_waitlist_pos,
        v_actor,
        v_actor
      )
      returning * into v_reg;

      v_registrations_changed := v_registrations_changed + 1;
      v_changes := v_changes || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'player_id', v_player_id,
          'from_status', null,
          'to_status', v_status
        )
      );

      if v_status = 'confirmed' then
        insert into tfh_admin.ledger_entries (
          player_id,
          session_id,
          registration_id,
          entry_type,
          amount_cents,
          source,
          reversal_of_id,
          operation_id,
          note,
          created_by
        ) values (
          v_player_id,
          p_session_id,
          v_reg.id,
          'charge',
          -v_session.fee_cents,
          'roster',
          null,
          p_operation_id::text || ':' || v_reg.id::text || ':charge',
          v_effective_reason,
          v_actor
        );
        v_charges_created := v_charges_created + 1;
      end if;
    else
      v_old_status := v_reg.status;
      v_old_waitlist_pos := v_reg.waitlist_position;
      v_status_changed := (v_old_status <> v_status);
      v_pos_changed := (
        v_status = 'waitlisted'
        and v_waitlist_pos is not null
        and v_old_waitlist_pos is distinct from v_waitlist_pos
      );

      if v_status_changed or v_pos_changed then
        if v_old_status = 'confirmed' and v_status <> 'confirmed' and v_effective_reason is null then
          raise exception 'reason is required when removing a confirmed player' using errcode = '22023';
        end if;
        if v_session.status = 'confirmed' and v_effective_reason is null then
          raise exception 'reason is required for changes to a confirmed session' using errcode = '22023';
        end if;

        update tfh_admin.registrations
        set status = v_status,
            waitlist_position = v_effective_waitlist_pos,
            updated_at = now(),
            updated_by = v_actor
        where id = v_reg.id
        returning * into v_reg;

        v_registrations_changed := v_registrations_changed + 1;
        v_changes := v_changes || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'player_id', v_player_id,
            'from_status', v_old_status,
            'to_status', v_status
          )
        );
      end if;

      if v_status = 'confirmed' and not v_has_active_charge then
        insert into tfh_admin.ledger_entries (
          player_id,
          session_id,
          registration_id,
          entry_type,
          amount_cents,
          source,
          reversal_of_id,
          operation_id,
          note,
          created_by
        ) values (
          v_player_id,
          p_session_id,
          v_reg.id,
          'charge',
          -v_session.fee_cents,
          'roster',
          null,
          p_operation_id::text || ':' || v_reg.id::text || ':charge',
          v_effective_reason,
          v_actor
        );
        v_charges_created := v_charges_created + 1;
      elsif v_status <> 'confirmed' and v_has_active_charge then
        if v_effective_reason is null then
          raise exception 'reason is required when reversing a charge' using errcode = '22023';
        end if;

        insert into tfh_admin.ledger_entries (
          player_id,
          session_id,
          registration_id,
          entry_type,
          amount_cents,
          source,
          reversal_of_id,
          operation_id,
          note,
          created_by
        ) values (
          v_player_id,
          p_session_id,
          v_reg.id,
          'charge_reversal',
          -v_active_charge.amount_cents,
          'roster',
          v_active_charge.id,
          p_operation_id::text || ':' || v_reg.id::text || ':charge_reversal',
          v_effective_reason,
          v_actor
        );
        v_charges_reversed := v_charges_reversed + 1;
      end if;
    end if;
  end loop;

  if v_was_draft or v_registrations_changed > 0 or v_charges_created > 0 or v_charges_reversed > 0 then
    update tfh_admin.sessions
    set status = case when status = 'draft' then 'confirmed' else status end,
        roster_version = roster_version + 1,
        updated_at = now(),
        updated_by = v_actor
    where id = p_session_id
    returning * into v_session;
  end if;

  select
    count(*) filter (where r.status = 'confirmed')::integer,
    count(*) filter (where r.status = 'waitlisted')::integer,
    count(*) filter (where r.status = 'withdrawn')::integer
  into v_confirmed_count, v_waitlisted_count, v_withdrawn_count
  from tfh_admin.registrations as r
  where r.session_id = p_session_id;

  select coalesce(-sum(l.amount_cents), 0)::integer
  into v_net_charges_cents
  from tfh_admin.ledger_entries as l
  where l.session_id = p_session_id
    and l.entry_type in ('charge', 'charge_reversal');

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    reason,
    operation_id,
    details
  ) values (
    'roster_confirmed',
    'session',
    p_session_id,
    v_actor,
    'authenticated',
    v_reason,
    p_operation_id,
    pg_catalog.jsonb_build_object(
      'roster_version', v_session.roster_version,
      'confirmed_count', v_confirmed_count,
      'waitlisted_count', v_waitlisted_count,
      'withdrawn_count', v_withdrawn_count,
      'charges_created', v_charges_created,
      'charges_reversed', v_charges_reversed,
      'registrations_changed', v_registrations_changed,
      'net_charges_cents', v_net_charges_cents,
      'changes', v_changes
    )
  );

  return pg_catalog.jsonb_build_object(
    'already_applied', false,
    'operation_id', p_operation_id,
    'session_id', p_session_id,
    'session_status', v_session.status,
    'roster_version', v_session.roster_version,
    'confirmed_count', v_confirmed_count,
    'waitlisted_count', v_waitlisted_count,
    'withdrawn_count', v_withdrawn_count,
    'charges_created', v_charges_created,
    'charges_reversed', v_charges_reversed,
    'registrations_changed', v_registrations_changed,
    'net_charges_cents', v_net_charges_cents
  );
end;
$$;
revoke all on function tfh_admin.confirm_roster(uuid, uuid, jsonb, integer, text) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.confirm_roster(uuid, uuid, jsonb, integer, text) to authenticated;

-- Admin RPC: post-confirmation single-player correction (late player, explicit
-- waitlist promotion, withdrawal/removal, reconfirmation). Always requires a
-- reason, runs under the session row lock, appends waitlisted players after
-- existing reserves when position is omitted, bumps `sessions.roster_version`,
-- and is idempotent by operation_id.
create function tfh_admin.correct_registration(
  p_session_id uuid,
  p_player_id uuid,
  p_status text,
  p_reason text,
  p_operation_id uuid,
  p_waitlist_position integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := tfh_admin.require_admin();
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_session tfh_admin.sessions%rowtype;
  v_timezone text;
  v_today_local date;
  v_existing_audit tfh_admin.audit_events%rowtype;
  v_reg tfh_admin.registrations%rowtype;
  v_has_reg boolean;
  v_old_status text := null;
  v_old_waitlist_pos integer := null;
  v_effective_waitlist_pos integer := null;
  v_active_charge tfh_admin.ledger_entries%rowtype;
  v_has_active_charge boolean := false;
  v_changed boolean := false;
  v_charge_effect_cents integer := 0;
begin
  if p_session_id is null then
    raise exception 'session_id is required' using errcode = '22023';
  end if;
  if p_player_id is null then
    raise exception 'player_id is required' using errcode = '22023';
  end if;
  if p_operation_id is null then
    raise exception 'operation_id is required' using errcode = '22023';
  end if;
  if p_status is null or p_status not in ('confirmed', 'waitlisted', 'withdrawn') then
    raise exception 'invalid registration status' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_reason) < 3 or pg_catalog.char_length(v_reason) > 500 then
    raise exception 'reason must be 3 to 500 characters' using errcode = '22023';
  end if;
  if p_waitlist_position is not null
     and (p_status <> 'waitlisted' or p_waitlist_position < 1 or p_waitlist_position > 500) then
    raise exception 'waitlist_position is valid only for waitlisted entries (1 to 500)' using errcode = '22023';
  end if;

  select *
  into v_session
  from tfh_admin.sessions as s
  where s.id = p_session_id
  for update;

  if not found then
    raise exception 'session not found' using errcode = '22023';
  end if;
  if v_session.status <> 'confirmed' then
    raise exception 'confirm the roster before making post-confirmation corrections' using errcode = '22023';
  end if;

  -- Idempotent replay check under the session lock.
  select *
  into v_existing_audit
  from tfh_admin.audit_events as ae
  where ae.operation_id = p_operation_id;

  if found then
    if v_existing_audit.event_type = 'registration_corrected'
       and (v_existing_audit.details ->> 'session_id')::uuid = p_session_id
       and (v_existing_audit.details ->> 'player_id')::uuid = p_player_id then
      return pg_catalog.jsonb_build_object(
        'already_applied', true,
        'operation_id', p_operation_id,
        'registration_id', v_existing_audit.entity_id,
        'status', v_existing_audit.details ->> 'to_status',
        'roster_version', v_session.roster_version,
        'changed', false,
        'charge_effect_cents', 0
      );
    end if;
    raise exception 'operation_id already used' using errcode = '23505';
  end if;

  select coalesce(st.timezone, 'Europe/Amsterdam')
  into v_timezone
  from tfh_admin.settings as st
  where st.id = true;

  v_today_local := (now() at time zone coalesce(v_timezone, 'Europe/Amsterdam'))::date;
  if v_session.session_date > v_today_local then
    raise exception 'cannot charge or correct a session before its session date' using errcode = '22023';
  end if;

  if not exists (select 1 from tfh_admin.players as p where p.id = p_player_id) then
    raise exception 'player not found' using errcode = '22023';
  end if;

  select *
  into v_reg
  from tfh_admin.registrations as r
  where r.session_id = p_session_id
    and r.player_id = p_player_id
  for update;
  v_has_reg := found;

  if p_status = 'waitlisted' then
    if p_waitlist_position is not null then
      v_effective_waitlist_pos := p_waitlist_position;
    elsif v_has_reg and v_reg.status = 'waitlisted' and v_reg.waitlist_position is not null then
      v_effective_waitlist_pos := v_reg.waitlist_position;
    else
      -- Append strictly after all existing reserves, preserving gapped positions (e.g. R2, R5 -> R6).
      select greatest(coalesce(max(r.waitlist_position), 0), count(*)::integer) + 1
      into v_effective_waitlist_pos
      from tfh_admin.registrations as r
      where r.session_id = p_session_id
        and r.status = 'waitlisted'
        and r.player_id <> p_player_id;

      if v_effective_waitlist_pos > 500 then
        raise exception 'waiting list position limit exceeded' using errcode = '22023';
      end if;
    end if;
  end if;

  if v_has_reg then
    v_old_status := v_reg.status;
    v_old_waitlist_pos := v_reg.waitlist_position;

    select c.*
    into v_active_charge
    from tfh_admin.ledger_entries as c
    where c.registration_id = v_reg.id
      and c.entry_type = 'charge'
      and not exists (
        select 1
        from tfh_admin.ledger_entries as rev
        where rev.reversal_of_id = c.id
      )
    limit 1;
    v_has_active_charge := found;

    if v_old_status <> p_status
       or (p_status = 'waitlisted' and v_old_waitlist_pos is distinct from v_effective_waitlist_pos) then
      update tfh_admin.registrations
      set status = p_status,
          waitlist_position = v_effective_waitlist_pos,
          updated_at = now(),
          updated_by = v_actor
      where id = v_reg.id
      returning * into v_reg;
      v_changed := true;
    end if;
  else
    insert into tfh_admin.registrations (
      session_id,
      player_id,
      status,
      waitlist_position,
      created_by,
      updated_by
    ) values (
      p_session_id,
      p_player_id,
      p_status,
      v_effective_waitlist_pos,
      v_actor,
      v_actor
    )
    returning * into v_reg;
    v_changed := true;
  end if;

  if p_status = 'confirmed' and not v_has_active_charge then
    insert into tfh_admin.ledger_entries (
      player_id,
      session_id,
      registration_id,
      entry_type,
      amount_cents,
      source,
      reversal_of_id,
      operation_id,
      note,
      created_by
    ) values (
      p_player_id,
      p_session_id,
      v_reg.id,
      'charge',
      -v_session.fee_cents,
      'roster',
      null,
      p_operation_id::text,
      v_reason,
      v_actor
    );
    v_charge_effect_cents := v_session.fee_cents;
  elsif p_status <> 'confirmed' and v_has_active_charge then
    insert into tfh_admin.ledger_entries (
      player_id,
      session_id,
      registration_id,
      entry_type,
      amount_cents,
      source,
      reversal_of_id,
      operation_id,
      note,
      created_by
    ) values (
      p_player_id,
      p_session_id,
      v_reg.id,
      'charge_reversal',
      -v_active_charge.amount_cents,
      'roster',
      v_active_charge.id,
      p_operation_id::text,
      v_reason,
      v_actor
    );
    v_charge_effect_cents := v_active_charge.amount_cents;
  end if;

  if v_changed or v_charge_effect_cents <> 0 then
    update tfh_admin.sessions
    set roster_version = roster_version + 1,
        updated_at = now(),
        updated_by = v_actor
    where id = p_session_id
    returning * into v_session;
  end if;

  insert into tfh_admin.audit_events (
    event_type,
    entity_type,
    entity_id,
    actor_user_id,
    actor_role,
    reason,
    operation_id,
    details
  ) values (
    'registration_corrected',
    'registration',
    v_reg.id,
    v_actor,
    'authenticated',
    v_reason,
    p_operation_id,
    pg_catalog.jsonb_build_object(
      'session_id', p_session_id,
      'player_id', p_player_id,
      'from_status', v_old_status,
      'to_status', p_status,
      'waitlist_position', v_reg.waitlist_position,
      'roster_version', v_session.roster_version,
      'charge_effect_cents', v_charge_effect_cents
    )
  );

  return pg_catalog.jsonb_build_object(
    'already_applied', false,
    'operation_id', p_operation_id,
    'registration_id', v_reg.id,
    'status', v_reg.status,
    'waitlist_position', v_reg.waitlist_position,
    'roster_version', v_session.roster_version,
    'changed', v_changed,
    'charge_effect_cents', v_charge_effect_cents
  );
end;
$$;
revoke all on function tfh_admin.correct_registration(uuid, uuid, text, text, uuid, integer) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.correct_registration(uuid, uuid, text, text, uuid, integer) to authenticated;

-- Admin RPC: server-side aggregated session summaries (counts and net charges)
-- so the overview never truncates at PostgREST's 1,000-row API cap.
create function tfh_admin.list_sessions_summary(p_limit integer default 100)
returns table (
  id uuid,
  session_date date,
  day_type text,
  fee_cents integer,
  capacity integer,
  capacity_provisional boolean,
  status text,
  roster_version integer,
  confirmed_count integer,
  waitlisted_count integer,
  withdrawn_count integer,
  net_charges_cents integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_limit integer := coalesce(p_limit, 100);
begin
  perform tfh_admin.require_admin();

  if v_limit < 1 or v_limit > 200 then
    raise exception 'limit must be between 1 and 200' using errcode = '22023';
  end if;

  return query
  with recent as (
    select
      s.id,
      s.session_date,
      s.day_type,
      s.fee_cents,
      s.capacity,
      s.capacity_provisional,
      s.status,
      s.roster_version
    from tfh_admin.sessions as s
    order by s.session_date desc
    limit v_limit
  ),
  reg_counts as (
    select
      r.session_id,
      count(*) filter (where r.status = 'confirmed')::integer as confirmed_count,
      count(*) filter (where r.status = 'waitlisted')::integer as waitlisted_count,
      count(*) filter (where r.status = 'withdrawn')::integer as withdrawn_count
    from tfh_admin.registrations as r
    join recent on recent.id = r.session_id
    group by r.session_id
  ),
  ledger_totals as (
    select
      l.session_id,
      coalesce(-sum(l.amount_cents), 0)::integer as net_charges_cents
    from tfh_admin.ledger_entries as l
    join recent on recent.id = l.session_id
    where l.entry_type in ('charge', 'charge_reversal')
    group by l.session_id
  )
  select
    recent.id,
    recent.session_date,
    recent.day_type,
    recent.fee_cents,
    recent.capacity,
    recent.capacity_provisional,
    recent.status,
    recent.roster_version,
    coalesce(reg_counts.confirmed_count, 0) as confirmed_count,
    coalesce(reg_counts.waitlisted_count, 0) as waitlisted_count,
    coalesce(reg_counts.withdrawn_count, 0) as withdrawn_count,
    coalesce(ledger_totals.net_charges_cents, 0) as net_charges_cents
  from recent
  left join reg_counts on reg_counts.session_id = recent.id
  left join ledger_totals on ledger_totals.session_id = recent.id
  order by recent.session_date desc;
end;
$$;
revoke all on function tfh_admin.list_sessions_summary(integer) from public, anon, authenticated, service_role;
grant execute on function tfh_admin.list_sessions_summary(integer) to authenticated;
