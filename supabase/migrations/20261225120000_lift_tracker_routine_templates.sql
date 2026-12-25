-- Lift Tracker: stored routine templates and arbitrary routine keys
-- (docs/decisions.md ADR-003, ADR-004, ADR-005, ADR-007, ADR-012, ADR-014;
-- VBTRNK/lift-tracker#33, Decision 2B).
-- Catalogued in VBTRNK/supabase; this file and the catalogue's copy are
-- byte-identical.
--
-- Security model:
-- - `lift_tracker.routine_templates` has RLS enabled, all privileges revoked
--   from `public`, `anon`, `authenticated` and `service_role`, and
--   SELECT/INSERT/UPDATE/DELETE granted to `authenticated` only.
-- - Four PERMISSIVE policies require both `owner_id = auth.uid()` and
--   `lift_tracker.is_allowed()`. `anon` and `service_role` get nothing.
-- - `workouts.routine_key` is widened from `('A', 'B')` to the same bounded
--   slug check so user-created templates can be logged as presets while
--   `workouts_source_shape` continues requiring `routine_key is not null`
--   iff `source = 'preset'`.
--
-- Rollback (deploy the app without `/routines` first; keep the widened
-- `workouts_routine_key_check` if any finished workout uses a non-A/B key):
--   drop table lift_tracker.routine_templates;
--   -- Only if no workout row uses a routine_key outside ('A', 'B'):
--   -- alter table lift_tracker.workouts
--   --   drop constraint workouts_routine_key_check,
--   --   add constraint workouts_routine_key_check check (routine_key in ('A', 'B'));

create table lift_tracker.routine_templates (
  owner_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  routine_key text not null check (
    pg_catalog.char_length(routine_key) between 1 and 64
    and pg_catalog.btrim(routine_key) = routine_key
    and routine_key ~ '^[A-Za-z0-9_-]+$'
  ),
  title text not null check (
    pg_catalog.char_length(title) <= 200 and pg_catalog.btrim(title) <> ''
  ),
  position integer not null check (position >= 0),
  in_rotation boolean not null default true,
  slots jsonb not null check (
    pg_catalog.jsonb_typeof(slots) = 'array'
    and pg_catalog.jsonb_array_length(slots) between 1 and 30
  ),
  revision integer not null default 1 check (revision >= 1),
  updated_at timestamptz not null default now(),
  primary key (owner_id, routine_key)
);

alter table lift_tracker.routine_templates enable row level security;
revoke all on table lift_tracker.routine_templates from public, anon, authenticated, service_role;
grant select, insert, update, delete on table lift_tracker.routine_templates to authenticated;

create policy routine_templates_owner_select
  on lift_tracker.routine_templates
  for select
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy routine_templates_owner_insert
  on lift_tracker.routine_templates
  for insert
  to authenticated
  with check (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy routine_templates_owner_update
  on lift_tracker.routine_templates
  for update
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()))
  with check (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));
create policy routine_templates_owner_delete
  on lift_tracker.routine_templates
  for delete
  to authenticated
  using (owner_id = (select auth.uid()) and (select lift_tracker.is_allowed()));

alter table lift_tracker.workouts
  drop constraint workouts_routine_key_check,
  add constraint workouts_routine_key_check check (
    routine_key is null or (
      pg_catalog.char_length(routine_key) between 1 and 64
      and pg_catalog.btrim(routine_key) = routine_key
      and routine_key ~ '^[A-Za-z0-9_-]+$'
    )
  );
