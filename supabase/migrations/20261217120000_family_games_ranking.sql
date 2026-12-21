-- Family Games: a third game type, "ranking". Players are put in order by placement
-- (1st, 2nd, ...) instead of typing points. Think of games like dominoes.
--
-- The app stores the placement as points, higher is better: with n players the first
-- place gets n, the last gets 1. That way the existing rules (highest points wins,
-- ties share the win) and the standings work unchanged. The scores are written by
-- fg_write_match_scores and fg_save_match through their "other" branch, which already
-- stores the points sent and zero categories, so those functions do not change.
--
-- Changes:
-- * fg_games.type accepts 'ranking'.
-- * fg_create_game accepts 'ranking'.

alter table public.fg_games drop constraint fg_games_type_check;
alter table public.fg_games add constraint fg_games_type_check
  check (type in ('seven_wonders', 'other', 'ranking'));

create or replace function public.fg_create_game(
  p_name text,
  p_type text,
  p_description text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_email text;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated';
  end if;
  if p_type not in ('seven_wonders', 'other', 'ranking') then
    raise exception 'invalid_type';
  end if;
  if p_name is null or char_length(btrim(p_name)) = 0 then
    raise exception 'name_required';
  end if;

  select u.email into v_email
  from auth.users u
  where u.id = auth.uid();

  insert into public.fg_games (created_by, name, type, description)
  values (auth.uid(), btrim(p_name), p_type, coalesce(p_description, ''))
  returning id into v_id;

  insert into public.fg_game_members (game_id, user_id, email)
  values (v_id, auth.uid(), coalesce(v_email, ''));

  return v_id;
end;
$$;

notify pgrst, 'reload schema';
