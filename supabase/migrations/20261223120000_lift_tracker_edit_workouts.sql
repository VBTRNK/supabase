-- Lift Tracker: the owner may edit a finished workout logged in the app
-- (docs/decisions.md ADR-007, ADR-008, ADR-012; VBTRNK/lift-tracker#34).
-- Catalogued in VBTRNK/supabase; this file and the catalogue's copy are
-- byte-identical.
--
-- Security model:
-- - `authenticated` may update only `title`, `note`, `exercises` and
--   `revision`, by column grants. Id, owner, source, routine, import key and
--   times stay as finished. There is still no table-level UPDATE.
-- - The policy also needs `owner_id = auth.uid()`, an allow-list row and a
--   source other than `strong_import`, so imports can't be changed.
-- - `anon` and `service_role` still get nothing.
--
-- `revision` counts edits. A save names the revision it started from, so two
-- saves from the same one can't both land. Existing rows start at 1, and the
-- running app doesn't read or write the column.
--
-- Rollback (deploy the app without editing first; edits already made stay):
--   drop policy workouts_owner_update on lift_tracker.workouts;
--   revoke update (title, note, exercises, revision)
--     on lift_tracker.workouts from authenticated;
--   alter table lift_tracker.workouts drop column revision;

alter table lift_tracker.workouts
  add column revision integer not null default 1
  constraint workouts_revision_check check (revision >= 1);

grant update (title, note, exercises, revision) on lift_tracker.workouts to authenticated;

create policy workouts_owner_update
  on lift_tracker.workouts
  for update
  to authenticated
  using (
    owner_id = (select auth.uid())
    and (select lift_tracker.is_allowed())
    and source <> 'strong_import'
  )
  with check (
    owner_id = (select auth.uid())
    and (select lift_tracker.is_allowed())
    and source <> 'strong_import'
  );
