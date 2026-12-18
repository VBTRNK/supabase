-- Lift Tracker: schema, owner allow-list, workouts and body_metrics, RLS and
-- grants (docs/decisions.md ADR-003, ADR-004, ADR-005, ADR-007, ADR-012).
-- Catalogued in VBTRNK/supabase; this file and the catalogue's copy are
-- byte-identical.
--
-- Security model:
-- - Every object in `lift_tracker` is revoked from `public`, `anon`,
--   `authenticated` and `service_role` when it is created. Shared global
--   default privileges stay untouched, so other tools on the shared project
--   are unaffected and nothing here is reachable through `PUBLIC`.
-- - `authenticated` gets schema USAGE, SELECT/INSERT/DELETE on `workouts`
--   (finished workouts are never edited), SELECT/INSERT/UPDATE/DELETE on
--   `body_metrics` (a same-day upsert needs UPDATE), and EXECUTE on
--   `is_allowed()`. `anon` and `service_role` get nothing.
-- - `allowed_users` is the allow-list. Only `postgres` can read or change it;
--   it is created empty and the owner adds their own id in the SQL editor.
-- - Every policy needs both `owner_id = auth.uid()` and an allow-list row, so
--   a signed-in account that is not on the list sees and changes nothing.
--
-- Hosted steps outside this migration (the owner):
-- - Add `lift_tracker` to the Data API's exposed schemas, keeping the
--   existing entries.
-- - Insert the owner's auth user id into `lift_tracker.allowed_users`.
--
-- Rollback (nothing else depends on this schema):
--   drop schema lift_tracker cascade;

create schema lift_tracker;
revoke all on schema lift_tracker from public, anon, authenticated, service_role;
grant usage on schema lift_tracker to authenticated;

-- The allow-list (ADR-005). No grants and no policies: only `postgres`, the
-- table owner, can read or change it.
create table lift_tracker.allowed_users (
  user_id uuid primary key references auth.users (id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table lift_tracker.allowed_users enable row level security;
revoke all on table lift_tracker.allowed_users from public, anon, authenticated, service_role;

-- True when the caller is signed in and on the allow-list. Security definer,
-- because `authenticated` cannot read the allow-list itself. Read on every
-- call, so removing a row takes effect on the next request.
create function lift_tracker.is_allowed()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from lift_tracker.allowed_users as a
    where a.user_id = (select auth.uid())
  );
$$;
revoke all on function lift_tracker.is_allowed() from public, anon, authenticated, service_role;
grant execute on function lift_tracker.is_allowed() to authenticated;

-- One row per finished workout (ADR-007). The client generates `id` before
-- the first send, so a retried finish hits the primary key (ADR-008).
-- `exercises` is validated on the server (src/domain/validate.ts).
create table lift_tracker.workouts (
  id uuid primary key,
  owner_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  started_at timestamptz not null,
  ended_at timestamptz not null,
  title text not null check (
    pg_catalog.char_length(title) <= 200 and pg_catalog.btrim(title) <> ''
  ),
  note text check (note is null or pg_catalog.char_length(note) <= 5000),
  routine_key text check (routine_key in ('A', 'B')),
  source text not null check (source in ('preset', 'custom', 'strong_import')),
  import_key text check (
    import_key is null
    or (pg_catalog.char_length(import_key) <= 200 and pg_catalog.btrim(import_key) <> '')
  ),
  exercises jsonb not null check (
    pg_catalog.jsonb_typeof(exercises) = 'array'
    and pg_catalog.jsonb_array_length(exercises) >= 1
  ),
  constraint workouts_source_shape check (
    (source = 'preset' and routine_key is not null and import_key is null)
    or (source = 'custom' and routine_key is null and import_key is null)
    or (source = 'strong_import' and routine_key is null and import_key is not null)
  ),
  constraint workouts_time_order check (ended_at >= started_at)
);
create unique index workouts_owner_import_key_uidx
  on lift_tracker.workouts (owner_id, import_key)
  where import_key is not null;
-- History is paged in (started_at, id) order per owner.
create index workouts_owner_started_idx on lift_tracker.workouts (owner_id, started_at, id);
alter table lift_tracker.workouts enable row level security;
revoke all on table lift_tracker.workouts from public, anon, authenticated, service_role;
grant select, insert, delete on table lift_tracker.workouts to authenticated;

create policy workouts_owner_select
  on lift_tracker.workouts
  for select
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy workouts_owner_insert
  on lift_tracker.workouts
  for insert
  to authenticated
  with check (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy workouts_owner_delete
  on lift_tracker.workouts
  for delete
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));

-- One row per owner and local date (ADR-007, D4): weight, waist or both. A
-- same-day upsert names only the submitted columns, so the other one stays.
create table lift_tracker.body_metrics (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  logged_date date not null,
  weight_kg numeric(5, 2) check (weight_kg is null or (weight_kg > 0 and weight_kg <= 500)),
  waist_cm numeric(5, 1) check (waist_cm is null or (waist_cm > 0 and waist_cm <= 300)),
  constraint body_metrics_one_value check (weight_kg is not null or waist_cm is not null),
  constraint body_metrics_owner_date_key unique (owner_id, logged_date)
);
alter table lift_tracker.body_metrics enable row level security;
revoke all on table lift_tracker.body_metrics from public, anon, authenticated, service_role;
grant select, insert, update, delete on table lift_tracker.body_metrics to authenticated;

create policy body_metrics_owner_select
  on lift_tracker.body_metrics
  for select
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy body_metrics_owner_insert
  on lift_tracker.body_metrics
  for insert
  to authenticated
  with check (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy body_metrics_owner_update
  on lift_tracker.body_metrics
  for update
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()))
  with check (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy body_metrics_owner_delete
  on lift_tracker.body_metrics
  for delete
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
