-- Rest taken after each set of a workout.
--
-- * New nullable column gym_workout_sets."restSeconds". Every set saved before it keeps NULL,
--   which means "not recorded". Additive: the Flutter app ignores it and keeps working.
-- * gym_save_workout and gym_apply_action now write it when the set carries `restSeconds`.
--   Both are the previous definitions with only the set insert changed.
--
-- Note for the Flutter app: gym_save_workout replaces a workout's sets, so a workout saved from
-- Flutter (which does not send `restSeconds`) comes back with the rests cleared.

alter table public.gym_workout_sets
  add column if not exists "restSeconds" integer
    check ("restSeconds" is null or "restSeconds" >= 0);

create or replace function public.gym_save_workout(p_workout jsonb)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_id uuid := (p_workout ->> 'id')::uuid;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;

  insert into public.gym_workouts
    (id, "userId", date, "routineId", title, notes, "finishedAt", "createdAt", "updatedAt", "deletedAt")
  values (
    v_id,
    v_uid,
    (p_workout ->> 'date')::timestamptz,
    (p_workout ->> 'routineId')::uuid,
    coalesce(p_workout ->> 'title', ''),
    p_workout ->> 'notes',
    (p_workout ->> 'finishedAt')::timestamptz,
    coalesce((p_workout ->> 'createdAt')::timestamptz, now()),
    now(),
    null
  )
  on conflict (id) do update
    set date = excluded.date,
        "routineId" = excluded."routineId",
        title = excluded.title,
        notes = excluded.notes,
        "finishedAt" = excluded."finishedAt",
        "updatedAt" = now(),
        "deletedAt" = null
    where public.gym_workouts."userId" = v_uid;

  -- The id exists but belongs to someone else: the upsert updated nothing.
  if not found then
    raise exception 'not found' using errcode = '42501';
  end if;

  -- Sets go with their exercise row (on delete cascade).
  delete from public.gym_workout_exercises
  where "workoutId" = v_id and "userId" = v_uid;

  insert into public.gym_workout_exercises
    (id, "userId", "workoutId", "exerciseId", position, "plannedSets", "plannedReps", "plannedLoad", notes)
  select
    (e.value ->> 'id')::uuid,
    v_uid,
    v_id,
    (e.value ->> 'exerciseId')::uuid,
    e.ordinality::integer,
    (e.value -> 'planned' ->> 'sets')::integer,
    (e.value -> 'planned' ->> 'reps')::integer,
    (e.value -> 'planned' ->> 'load')::numeric,
    e.value ->> 'notes'
  from jsonb_array_elements(coalesce(p_workout -> 'exercises', '[]'::jsonb))
    with ordinality as e(value, ordinality);

  insert into public.gym_workout_sets
    ("userId", "workoutExerciseId", position, reps, load, completed, "restSeconds")
  select
    v_uid,
    (e.value ->> 'id')::uuid,
    s.ordinality::integer,
    coalesce((s.value ->> 'reps')::integer, 0),
    coalesce((s.value ->> 'load')::numeric, 0),
    coalesce((s.value ->> 'completed')::boolean, false),
    (s.value ->> 'restSeconds')::integer
  from jsonb_array_elements(coalesce(p_workout -> 'exercises', '[]'::jsonb)) as e(value),
    jsonb_array_elements(coalesce(e.value -> 'sets', '[]'::jsonb))
      with ordinality as s(value, ordinality);
end;
$$;

create or replace function public.gym_apply_action(p_action_id uuid, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  item jsonb;
  r jsonb;
  f jsonb;
  ent text;
  op text;
  rid uuid;
  owner uuid;
  is_deleted timestamptz;
  conflicts jsonb := '[]'::jsonb;
  tbl text;
  stamps jsonb := '{}'::jsonb;
  stamp timestamptz;
  restore boolean;
  found_row boolean;
begin
  if uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'items must be an array' using errcode = '22023';
  end if;

  if exists (select 1 from public.gym_applied_actions where id = p_action_id and "userId" = uid) then
    return jsonb_build_object('status', 'duplicate');
  end if;

  -- 1. Check every item before writing anything: shape, owner, and rows deleted elsewhere.
  for item in select value from jsonb_array_elements(p_items) loop
    ent := item->>'entity';
    op := item->>'op';
    if ent is null or ent not in ('exercise', 'routine', 'plan_day', 'workout', 'food', 'sleep', 'profile') then
      raise exception 'unknown entity: %', item using errcode = '22023';
    end if;
    if op is null or op not in ('upsert', 'delete') then
      raise exception 'unknown op: %', item using errcode = '22023';
    end if;
    if ent in ('plan_day', 'profile') then continue; end if;

    tbl := case ent
      when 'exercise' then 'gym_exercises'
      when 'routine' then 'gym_routines'
      when 'workout' then 'gym_workouts'
      when 'food' then 'gym_food_entries'
      else 'gym_sleep_entries' end;
    owner := null;
    is_deleted := null;
    execute format('select "userId", "deletedAt" from public.%I where id = $1', tbl)
      into owner, is_deleted using (item->>'id')::uuid;
    if owner is null then continue; end if;
    if owner <> uid then
      raise exception 'row belongs to another user' using errcode = '42501';
    end if;
    if op = 'upsert' and is_deleted is not null and not coalesce((item->>'restore')::boolean, false) then
      conflicts := conflicts || to_jsonb(item->>'id');
    end if;
  end loop;

  if jsonb_array_length(conflicts) > 0 then
    return jsonb_build_object('status', 'conflict', 'conflicts', conflicts);
  end if;

  -- 2. Write everything, in order.
  for item in select value from jsonb_array_elements(p_items) loop
    ent := item->>'entity';
    op := item->>'op';
    r := item->'row';
    f := item->'fields';
    if f is not null and jsonb_typeof(f) <> 'array' then f := null; end if;
    restore := coalesce((item->>'restore')::boolean, false);

    if ent = 'plan_day' then
      if op = 'delete' then
        delete from public.gym_weekly_plan
        where "userId" = uid and weekday = (item->>'id')::smallint;
      else
        insert into public.gym_weekly_plan ("userId", weekday, "routineId", "updatedAt")
        values (uid, (item->>'id')::smallint, (r->>'routineId')::uuid, now())
        on conflict ("userId", weekday) do update
          set "routineId" = excluded."routineId", "updatedAt" = now();
      end if;
      continue;
    end if;

    if ent = 'profile' then
      -- One row per user, never deleted by the app.
      if op = 'delete' then
        raise exception 'a profile cannot be deleted' using errcode = '22023';
      end if;
      select exists (select 1 from public.gym_nutrition_profiles where "userId" = uid) into found_row;
      if found_row and f is not null then
        update public.gym_nutrition_profiles p set
          sex = case when f ? 'sex' then r->>'sex' else p.sex end,
          age = case when f ? 'age' then (r->>'age')::integer else p.age end,
          "weightKg" = case when f ? 'weightKg' then (r->>'weightKg')::numeric else p."weightKg" end,
          "heightCm" = case when f ? 'heightCm' then (r->>'heightCm')::numeric else p."heightCm" end,
          activity = case when f ? 'activity' then r->>'activity' else p.activity end,
          goal = case when f ? 'goal' then r->>'goal' else p.goal end,
          "updatedAt" = now()
        where p."userId" = uid;
      else
        insert into public.gym_nutrition_profiles as p
          ("userId", sex, age, "weightKg", "heightCm", activity, goal, "updatedAt")
        values (uid, r->>'sex', (r->>'age')::integer, (r->>'weightKg')::numeric,
                (r->>'heightCm')::numeric, r->>'activity', r->>'goal', now())
        on conflict ("userId") do update set
          sex = excluded.sex, age = excluded.age, "weightKg" = excluded."weightKg",
          "heightCm" = excluded."heightCm", activity = excluded.activity, goal = excluded.goal,
          "updatedAt" = now();
      end if;
      stamps := stamps || jsonb_build_object(
        item->>'id',
        (select to_char("updatedAt" at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
           from public.gym_nutrition_profiles where "userId" = uid));
      continue;
    end if;

    rid := (item->>'id')::uuid;
    tbl := case ent
      when 'exercise' then 'gym_exercises'
      when 'routine' then 'gym_routines'
      when 'workout' then 'gym_workouts'
      when 'food' then 'gym_food_entries'
      else 'gym_sleep_entries' end;

    if op = 'delete' then
      execute format(
        'update public.%I set "deletedAt" = now(), "updatedAt" = now() where id = $1 and "userId" = $2 and "deletedAt" is null',
        tbl) using rid, uid;
      if ent = 'routine' then
        delete from public.gym_weekly_plan where "routineId" = rid and "userId" = uid;
      end if;
      continue;
    end if;

    execute format('select exists (select 1 from public.%I where id = $1)', tbl) into found_row using rid;

    if ent = 'exercise' then
      if found_row and f is not null then
        update public.gym_exercises e set
          name = case when f ? 'name' then r->>'name' else e.name end,
          "primaryMuscles" = case when f ? 'primaryMuscles' then public.gym_apply_text_array(r->'primaryMuscles') else e."primaryMuscles" end,
          "secondaryMuscles" = case when f ? 'secondaryMuscles' then public.gym_apply_text_array(r->'secondaryMuscles') else e."secondaryMuscles" end,
          equipment = case when f ? 'equipment' then r->>'equipment' else e.equipment end,
          "loadType" = case when f ? 'loadType' then r->>'loadType' else e."loadType" end,
          notes = case when f ? 'notes' then r->>'notes' else e.notes end,
          "imagePaths" = case when f ? 'imagePaths' then public.gym_apply_text_array(r->'imagePaths') else e."imagePaths" end,
          "updatedAt" = now(),
          "deletedAt" = case when restore then null else e."deletedAt" end
        where e.id = rid and e."userId" = uid;
      else
        insert into public.gym_exercises as e
          (id, "userId", name, "primaryMuscles", "secondaryMuscles", equipment, "loadType", notes,
           "imagePaths", "createdAt", "updatedAt", "deletedAt")
        values (rid, uid, r->>'name', public.gym_apply_text_array(r->'primaryMuscles'),
                public.gym_apply_text_array(r->'secondaryMuscles'), coalesce(r->>'equipment', 'other'),
                coalesce(r->>'loadType', 'weight'), r->>'notes', public.gym_apply_text_array(r->'imagePaths'),
                coalesce((r->>'createdAt')::timestamptz, now()), now(), null)
        on conflict (id) do update set
          name = excluded.name, "primaryMuscles" = excluded."primaryMuscles",
          "secondaryMuscles" = excluded."secondaryMuscles", equipment = excluded.equipment,
          "loadType" = excluded."loadType", notes = excluded.notes, "imagePaths" = excluded."imagePaths",
          "updatedAt" = now(), "deletedAt" = null;
      end if;

    elsif ent = 'routine' then
      if found_row and f is not null then
        update public.gym_routines t set
          title = case when f ? 'title' then r->>'title' else t.title end,
          notes = case when f ? 'notes' then r->>'notes' else t.notes end,
          "updatedAt" = now(),
          "deletedAt" = case when restore then null else t."deletedAt" end
        where t.id = rid and t."userId" = uid;
      else
        insert into public.gym_routines as t (id, "userId", title, notes, "createdAt", "updatedAt", "deletedAt")
        values (rid, uid, r->>'title', r->>'notes', coalesce((r->>'createdAt')::timestamptz, now()), now(), null)
        on conflict (id) do update set
          title = excluded.title, notes = excluded.notes, "updatedAt" = now(), "deletedAt" = null;
      end if;
      -- The planned exercises are replaced as a whole, and only when the app sent them.
      if not found_row or f is null or f ? 'exercises' then
        delete from public.gym_routine_exercises where "routineId" = rid and "userId" = uid;
        insert into public.gym_routine_exercises
          ("userId", "routineId", "exerciseId", position, sets, reps, load, notes)
        select uid, rid, (e.value->>'exerciseId')::uuid, e.ordinality::integer,
               (e.value->>'sets')::integer, (e.value->>'reps')::integer,
               (e.value->>'load')::numeric, e.value->>'notes'
        from jsonb_array_elements(case when jsonb_typeof(r->'exercises') = 'array' then r->'exercises' else '[]'::jsonb end)
          with ordinality as e(value, ordinality);
      end if;

    elsif ent = 'workout' then
      if found_row and f is not null then
        update public.gym_workouts t set
          date = case when f ? 'date' then (r->>'date')::timestamptz else t.date end,
          "routineId" = case when f ? 'routineId' then (r->>'routineId')::uuid else t."routineId" end,
          title = case when f ? 'title' then coalesce(r->>'title', '') else t.title end,
          notes = case when f ? 'notes' then r->>'notes' else t.notes end,
          "finishedAt" = case when f ? 'finishedAt' then (r->>'finishedAt')::timestamptz else t."finishedAt" end,
          "updatedAt" = now(),
          "deletedAt" = case when restore then null else t."deletedAt" end
        where t.id = rid and t."userId" = uid;
      else
        insert into public.gym_workouts as t
          (id, "userId", date, "routineId", title, notes, "finishedAt", "createdAt", "updatedAt", "deletedAt")
        values (rid, uid, (r->>'date')::timestamptz, (r->>'routineId')::uuid, coalesce(r->>'title', ''),
                r->>'notes', (r->>'finishedAt')::timestamptz,
                coalesce((r->>'createdAt')::timestamptz, now()), now(), null)
        on conflict (id) do update set
          date = excluded.date, "routineId" = excluded."routineId", title = excluded.title,
          notes = excluded.notes, "finishedAt" = excluded."finishedAt", "updatedAt" = now(), "deletedAt" = null;
      end if;
      -- Exercises and their sets are replaced as a whole (sets go with their exercise).
      if not found_row or f is null or f ? 'exercises' then
        delete from public.gym_workout_exercises where "workoutId" = rid and "userId" = uid;
        insert into public.gym_workout_exercises
          (id, "userId", "workoutId", "exerciseId", position, "plannedSets", "plannedReps", "plannedLoad", notes)
        select (e.value->>'id')::uuid, uid, rid, (e.value->>'exerciseId')::uuid, e.ordinality::integer,
               (e.value->'planned'->>'sets')::integer, (e.value->'planned'->>'reps')::integer,
               (e.value->'planned'->>'load')::numeric, e.value->>'notes'
        from jsonb_array_elements(case when jsonb_typeof(r->'exercises') = 'array' then r->'exercises' else '[]'::jsonb end)
          with ordinality as e(value, ordinality);
        insert into public.gym_workout_sets
          ("userId", "workoutExerciseId", position, reps, load, completed, "restSeconds")
        select uid, (e.value->>'id')::uuid, s.ordinality::integer,
               coalesce((s.value->>'reps')::integer, 0), coalesce((s.value->>'load')::numeric, 0),
               coalesce((s.value->>'completed')::boolean, false),
               (s.value->>'restSeconds')::integer
        from jsonb_array_elements(case when jsonb_typeof(r->'exercises') = 'array' then r->'exercises' else '[]'::jsonb end) as e(value),
          jsonb_array_elements(case when jsonb_typeof(e.value->'sets') = 'array' then e.value->'sets' else '[]'::jsonb end)
            with ordinality as s(value, ordinality);
      end if;

    elsif ent = 'food' then
      if found_row and f is not null then
        update public.gym_food_entries t set
          date = case when f ? 'date' then (r->>'date')::timestamptz else t.date end,
          meal = case when f ? 'meal' then coalesce(r->>'meal', 'snack') else t.meal end,
          "proteinGrams" = case when f ? 'proteinGrams' then coalesce((r->>'proteinGrams')::numeric, 0) else t."proteinGrams" end,
          calories = case when f ? 'calories' then coalesce((r->>'calories')::numeric, 0) else t.calories end,
          details = case when f ? 'details' then coalesce(r->>'details', '') else t.details end,
          "updatedAt" = now(),
          "deletedAt" = case when restore then null else t."deletedAt" end
        where t.id = rid and t."userId" = uid;
      else
        insert into public.gym_food_entries as t
          (id, "userId", date, meal, "proteinGrams", calories, details, "createdAt", "updatedAt", "deletedAt")
        values (rid, uid, (r->>'date')::timestamptz, coalesce(r->>'meal', 'snack'),
                coalesce((r->>'proteinGrams')::numeric, 0), coalesce((r->>'calories')::numeric, 0),
                coalesce(r->>'details', ''), coalesce((r->>'createdAt')::timestamptz, now()), now(), null)
        on conflict (id) do update set
          date = excluded.date, meal = excluded.meal, "proteinGrams" = excluded."proteinGrams",
          calories = excluded.calories, details = excluded.details, "updatedAt" = now(), "deletedAt" = null;
      end if;

    else -- sleep
      if found_row and f is not null then
        update public.gym_sleep_entries t set
          "startAt" = case when f ? 'startAt' then (r->>'startAt')::timestamptz else t."startAt" end,
          "endAt" = case when f ? 'endAt' then (r->>'endAt')::timestamptz else t."endAt" end,
          "isNap" = case when f ? 'isNap' then coalesce((r->>'isNap')::boolean, false) else t."isNap" end,
          "deepPercent" = case when f ? 'deepPercent' then (r->>'deepPercent')::numeric else t."deepPercent" end,
          "remPercent" = case when f ? 'remPercent' then (r->>'remPercent')::numeric else t."remPercent" end,
          awakenings = case when f ? 'awakenings' then (r->>'awakenings')::integer else t.awakenings end,
          "awakeMinutes" = case when f ? 'awakeMinutes' then (r->>'awakeMinutes')::integer else t."awakeMinutes" end,
          "updatedAt" = now(),
          "deletedAt" = case when restore then null else t."deletedAt" end
        where t.id = rid and t."userId" = uid;
      else
        insert into public.gym_sleep_entries as t
          (id, "userId", "startAt", "endAt", "isNap", "deepPercent", "remPercent", awakenings, "awakeMinutes",
           "createdAt", "updatedAt", "deletedAt")
        values (rid, uid, (r->>'startAt')::timestamptz, (r->>'endAt')::timestamptz,
                coalesce((r->>'isNap')::boolean, false), (r->>'deepPercent')::numeric, (r->>'remPercent')::numeric,
                (r->>'awakenings')::integer, (r->>'awakeMinutes')::integer,
                coalesce((r->>'createdAt')::timestamptz, now()), now(), null)
        on conflict (id) do update set
          "startAt" = excluded."startAt", "endAt" = excluded."endAt", "isNap" = excluded."isNap",
          "deepPercent" = excluded."deepPercent", "remPercent" = excluded."remPercent",
          awakenings = excluded.awakenings, "awakeMinutes" = excluded."awakeMinutes",
          "updatedAt" = now(), "deletedAt" = null;
      end if;
    end if;

    -- The updatedAt the server gave the row, so the app's next edit starts from it.
    execute format('select "updatedAt" from public.%I where id = $1', tbl) into stamp using rid;
    stamps := stamps || jsonb_build_object(
      item->>'id', to_char(stamp at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
  end loop;

  insert into public.gym_applied_actions (id, "userId") values (p_action_id, uid);
  return jsonb_build_object('status', 'applied', 'updatedAt', stamps);
end;
$$;
