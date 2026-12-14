-- Rest after each set: new sets default to 2:30 (150 seconds).
--
-- gym_workout_sets."restSeconds" (added by 20261213120000) is nullable and sets saved
-- without a rest keep NULL, which the app shows as "--:--". From now on a set inserted
-- without a rest gets 150 seconds, both when the column is left out and when NULL is
-- sent explicitly (gym_save_workout and gym_apply_action always send the key, possibly null).
--
-- Existing rows are not changed: sets already saved as NULL stay "not recorded".
-- Editing a set later keeps the value the app saves, as before.

alter table public.gym_workout_sets
  alter column "restSeconds" set default 150;

create or replace function public.gym_workout_sets_default_rest()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new."restSeconds" is null then
    new."restSeconds" := 150;
  end if;
  return new;
end;
$$;

create trigger gym_workout_sets_default_rest
  before insert on public.gym_workout_sets
  for each row execute function public.gym_workout_sets_default_rest();
