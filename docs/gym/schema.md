# Gym Tracker schema

Migrations: [`20261108120000_gym_tracker.sql`](../../supabase/migrations/20261108120000_gym_tracker.sql) (exercises, routines, workouts) and [`20261123120000_gym_nutrition_sleep.sql`](../../supabase/migrations/20261123120000_gym_nutrition_sleep.sql) (nutrition and sleep).

```mermaid
erDiagram
  gym_exercises ||--o{ gym_routine_exercises : "exerciseId"
  gym_routines ||--o{ gym_routine_exercises : "routineId"
  gym_routines ||--o{ gym_weekly_plan : "routineId"
  gym_routines |o--o{ gym_workouts : "routineId"
  gym_workouts ||--o{ gym_workout_exercises : "workoutId"
  gym_exercises ||--o{ gym_workout_exercises : "exerciseId"
  gym_workout_exercises ||--o{ gym_workout_sets : "workoutExerciseId"
```

| Table | What it holds |
|---|---|
| `gym_exercises` | Reusable exercise: name, `primaryMuscles` / `secondaryMuscles` (`text[]`), `equipment`, `loadType` (`weight` = pounds, `discs` = stack plates), notes, `imagePaths` in Storage. |
| `gym_routines` | A reusable training day (e.g. *Push*). |
| `gym_routine_exercises` | Ordered (`position`) planned lines: `sets`, `reps`, optional `load`. |
| `gym_weekly_plan` | `weekday` 1 (Monday) .. 7 → routine. No row = rest day. PK (`userId`, `weekday`). |
| `gym_workouts` | A logged day: `date`, title, notes, `finishedAt` (null = in progress), optional `routineId` it started from. |
| `gym_workout_exercises` | Ordered exercises of a workout, with the plan snapshot (`plannedSets`, `plannedReps`, `plannedLoad`; null when added ad hoc). |
| `gym_workout_sets` | Ordered sets: `reps`, `load`, `completed`, and `restSeconds` (rest after the set, 0..1200; NULL = not recorded; a new set without a rest gets 150 = 2:30). Only completed sets count in stats. |

- Every table has `"userId"` and the same four RLS policies (`auth.uid() = "userId"`); `anon` has no access.
- Child rows reference their parent and exercise through (`id`, `"userId"`), so a row cannot point at another user's data.
- `gym_exercises`, `gym_routines` and `gym_workouts` are soft-deleted (`deletedAt`). Workout history keeps pointing at deleted exercises.
- `load` is numeric: pounds for `loadType = 'weight'`, a disc count for `'discs'`. The app converts pounds to kg for display only.

## Nutrition and sleep

| Table | What it holds |
|---|---|
| `gym_nutrition_profiles` | One row per user (PK `userId`): `sex`, `age`, `weightKg`, `heightCm`, `activity` (`sedentary` .. `extreme`) and `goal` (`lose` / `maintain` / `gain`). The app estimates daily calories (Mifflin-St Jeor x activity, adjusted by goal) and protein (g per kg) from it. |
| `gym_food_entries` | Food log: `date`, `meal` (`breakfast` / `lunch` / `dinner` / `snack`), `proteinGrams`, `calories` (kcal), `details`. Soft-deleted. |
| `gym_sleep_entries` | `startAt`, `endAt` (at most 24 h), `isNap`. Nights also carry `deepPercent`, `remPercent` (sum <= 100), `awakenings` and `awakeMinutes`; for naps those four are null (enforced by a check). Soft-deleted. |

Same RLS policies as the rest. These tables are written with plain upserts, no RPCs.

## RPCs

The app saves a routine or a workout with all its children in one transaction. Payloads use the app's JSON shape. Functions are `security invoker`, so RLS still applies; saving an id that belongs to another user raises `not found` (42501).

| Function | Does |
|---|---|
| `gym_save_routine(p_routine jsonb)` | Upserts the routine and replaces its `gym_routine_exercises`. |
| `gym_delete_routine(p_id uuid)` | Soft-deletes the routine and removes its weekly plan days. |
| `gym_save_workout(p_workout jsonb)` | Upserts the workout and replaces its exercises and sets. |
| `gym_apply_action(p_action_id uuid, p_items jsonb)` | The iOS app's local-first sync (see below). `security definer`, uses `auth.uid()`. |

### `gym_apply_action`

One user action is one call: every item is applied in a single transaction, in array order, and `gym_applied_actions` (`userId`, `id`) remembers the action id, so sending it again answers `duplicate` and writes nothing. Items are `{entity, op, id, row, fields, restore}` with entity `exercise`, `routine`, `plan_day`, `workout`, `food`, `sleep` or `profile`. Only whitelisted columns are read, and rows must belong to the caller (another user's row raises 42501).

- An update sends `fields` (the changed columns); only those are written, so edits of different fields are both kept and the newest write wins per field. A routine or workout `row` carries its `exercises` (and sets) and replaces them as a whole when `exercises` is in `fields`, or on create.
- The only conflict is editing a row soft-deleted elsewhere: the answer is `{status: conflict, conflicts: [ids]}` and nothing is written. A delete always wins. `restore: true` ("keep mine") brings the row back.
- The answer is `{status: applied, updatedAt: {id: stamp}}`, with the server `updatedAt` (UTC, microseconds) of every upserted row.
- Deleting a routine also clears its `gym_weekly_plan` days. `plan_day` is deleted for real (no `deletedAt`). The Flutter app keeps using the older RPCs and tables.

## Storage

Private bucket `gym-exercise-images` (10 MB, images only). Objects live under `<userId>/<uuid>.<ext>`; policies only allow a user to read and write their own folder.
