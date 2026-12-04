-- Family Games: one atomic, idempotent function per user action, so the iOS app can work
-- offline and send what it did later (the same design as wallet_apply_action).
--
-- Everything here is additive. The existing fg_* functions keep their signature and
-- behaviour, and the Flutter app keeps working:
-- * fg_games and fg_matches get a nullable deleted_at (soft delete, written only by
--   fg_apply_action) and an updated_at trigger. Their select policies now hide rows with
--   deleted_at set, so a game or match deleted from the iOS app disappears for the Flutter
--   app too, exactly like a hard delete would.
-- * fg_applied_actions remembers which action ids were applied.
--
-- fg_apply_action(p_action_id, p_items):
-- * Items are applied in array order, in one transaction: all of them or none.
-- * entity is game, member or match; op is upsert or delete. Ids are chosen by the app.
-- * An update sends `fields`, the columns the user changed (game: name, type, description;
--   match: played_at, scores). Only those are written: last write wins per field.
-- * The only conflict is editing a row that was deleted elsewhere (soft-deleted, or gone).
--   The answer is status `conflict` with the ids, and nothing is written.
-- * A delete always wins: games and matches get deleted_at, members are removed.
-- * restore:true ("keep mine") brings a deleted game or match back (or writes it again).
-- * The answer lists the updated_at the server gave each written game and match (UTC,
--   microseconds), which the app adopts as the row's version.
-- * Access follows the existing rule: the caller must be a member (or the creator) of the
--   game. A member row can only be created for the caller; adding someone else still goes
--   through fg_add_member, which looks the user up by email.
-- * Scores of a match travel inside the match (`scores`: user_id, points and the seven
--   categories) and replace the old ones, with the same rules as fg_save_match.

alter table public.fg_games add column deleted_at timestamptz;
alter table public.fg_matches add column deleted_at timestamptz;

create or replace function public.fg_set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger fg_games_set_updated_at
  before update on public.fg_games
  for each row execute function public.fg_set_updated_at();

create trigger fg_matches_set_updated_at
  before update on public.fg_matches
  for each row execute function public.fg_set_updated_at();

alter policy fg_games_select on public.fg_games
  using (public.fg_can_access_game(id) and deleted_at is null);

alter policy fg_games_update on public.fg_games
  using (public.fg_can_access_game(id) and deleted_at is null)
  with check (public.fg_can_access_game(id));

alter policy fg_matches_select on public.fg_matches
  using (public.fg_can_access_game(game_id) and deleted_at is null);

create table public.fg_applied_actions (
  id uuid primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  applied_at timestamptz not null default now()
);

create index fg_applied_actions_user_id_idx on public.fg_applied_actions (user_id);

alter table public.fg_applied_actions enable row level security;

create policy fg_applied_actions_select on public.fg_applied_actions
  for select to authenticated
  using (user_id = auth.uid());

revoke all on public.fg_applied_actions from anon, public;
grant select on public.fg_applied_actions to authenticated;

-- Replaces the scores of a match with p_scores. Same rules as fg_save_match.
create or replace function public.fg_write_match_scores(
  p_match_id uuid,
  p_game_id uuid,
  p_type text,
  p_scores jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_elem jsonb;
  v_user uuid;
  v_email text;
  v_seen uuid[] := '{}';
  v_points int;
  v_maravilla int;
  v_monedas int;
  v_rojo int;
  v_azul int;
  v_amarillo int;
  v_verde int;
  v_morado int;
begin
  if p_scores is null or jsonb_typeof(p_scores) <> 'array'
     or jsonb_array_length(p_scores) < 2 then
    raise exception 'at_least_two_players';
  end if;

  delete from public.fg_match_scores where match_id = p_match_id;

  for v_elem in select value from jsonb_array_elements(p_scores)
  loop
    v_user := (v_elem->>'user_id')::uuid;
    if v_user = any (v_seen) then
      raise exception 'duplicate_player';
    end if;
    v_seen := array_append(v_seen, v_user);

    select m.email into v_email
    from public.fg_game_members m
    where m.game_id = p_game_id
      and m.user_id = v_user;

    if v_email is null then
      raise exception 'player_not_in_game';
    end if;

    v_maravilla := coalesce((v_elem->>'maravilla')::int, 0);
    v_monedas := coalesce((v_elem->>'monedas')::int, 0);
    v_rojo := coalesce((v_elem->>'rojo')::int, 0);
    v_azul := coalesce((v_elem->>'azul')::int, 0);
    v_amarillo := coalesce((v_elem->>'amarillo')::int, 0);
    v_verde := coalesce((v_elem->>'verde')::int, 0);
    v_morado := coalesce((v_elem->>'morado')::int, 0);

    if p_type = 'seven_wonders' then
      v_points := v_maravilla + v_monedas + v_rojo + v_azul + v_amarillo + v_verde + v_morado;
    else
      v_points := coalesce((v_elem->>'points')::int, 0);
      v_maravilla := 0;
      v_monedas := 0;
      v_rojo := 0;
      v_azul := 0;
      v_amarillo := 0;
      v_verde := 0;
      v_morado := 0;
    end if;

    insert into public.fg_match_scores (
      match_id, user_id, email, points,
      maravilla, monedas, rojo, azul, amarillo, verde, morado
    ) values (
      p_match_id, v_user, v_email, v_points,
      v_maravilla, v_monedas, v_rojo, v_azul, v_amarillo, v_verde, v_morado
    );
  end loop;
end;
$$;

revoke all on function public.fg_write_match_scores(uuid, uuid, text, jsonb) from public, anon, authenticated;

create or replace function public.fg_apply_action(p_action_id uuid, p_items jsonb)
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
  iid uuid;
  gid uuid;
  restore boolean;
  base_given boolean;
  row_exists boolean;
  row_deleted timestamptz;
  game_exists boolean;
  game_deleted timestamptz;
  game_type text;
  v_email text;
  conflicts jsonb := '[]'::jsonb;
  stamps jsonb := '{}'::jsonb;
  stamp timestamptz;
begin
  if uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'items must be an array' using errcode = '22023';
  end if;

  -- Two sends of the same action at once: the second waits, then sees it as a duplicate.
  perform pg_advisory_xact_lock(hashtextextended(p_action_id::text, 0));

  if exists (select 1 from public.fg_applied_actions where id = p_action_id and user_id = uid) then
    return jsonb_build_object('status', 'duplicate');
  end if;

  -- 1. Look for inconsistencies only: editing something that was deleted elsewhere.
  -- Nothing is written here.
  for item in select value from jsonb_array_elements(p_items) loop
    ent := item->>'entity';
    op := item->>'op';
    if ent is null or ent not in ('game', 'member', 'match') or op is null or op not in ('upsert', 'delete') then
      raise exception 'unknown item: %', item using errcode = '22023';
    end if;
    if op = 'delete' then continue; end if;

    iid := (item->>'id')::uuid;
    r := coalesce(item->'row', '{}'::jsonb);
    restore := coalesce((item->>'restore')::boolean, false);
    base_given := item->>'base' is not null;

    if ent = 'game' then
      select true, g.deleted_at into row_exists, row_deleted from public.fg_games g where g.id = iid;
      if coalesce(row_exists, false) then
        if not public.fg_can_access_game(iid) then
          raise exception 'not_a_member' using errcode = '42501';
        end if;
        if row_deleted is not null and not restore then
          conflicts := conflicts || to_jsonb(iid::text);
        end if;
      elsif base_given and not restore then
        -- The app knew this game, and the server no longer has it.
        conflicts := conflicts || to_jsonb(iid::text);
      end if;

    else
      -- member or match
      if ent = 'match' then
        select true, m.game_id, m.deleted_at into row_exists, gid, row_deleted
        from public.fg_matches m where m.id = iid;
      else
        select true, m.game_id, null::timestamptz into row_exists, gid, row_deleted
        from public.fg_game_members m where m.id = iid;
      end if;
      row_exists := coalesce(row_exists, false);
      if not row_exists then
        gid := (r->>'game_id')::uuid;
      end if;

      if ent = 'member' and (r->>'user_id')::uuid is distinct from uid then
        raise exception 'a member row can only be created for the caller' using errcode = '42501';
      end if;

      -- The game the row belongs to: either created by this same action, or already there.
      select true, g.deleted_at into game_exists, game_deleted from public.fg_games g where g.id = gid;
      game_exists := coalesce(game_exists, false);
      if not game_exists then
        if exists (
          select 1 from jsonb_array_elements(p_items) x
          where x->>'entity' = 'game' and x->>'op' = 'upsert' and (x->>'id')::uuid = gid
        ) then
          continue;
        end if;
        conflicts := conflicts || to_jsonb(iid::text);
        continue;
      end if;
      if not public.fg_can_access_game(gid) then
        raise exception 'not_a_member' using errcode = '42501';
      end if;
      if game_deleted is not null and not restore then
        conflicts := conflicts || to_jsonb(iid::text);
        continue;
      end if;
      if ent = 'match' then
        if row_exists and row_deleted is not null and not restore then
          conflicts := conflicts || to_jsonb(iid::text);
        elsif not row_exists and base_given and not restore then
          conflicts := conflicts || to_jsonb(iid::text);
        end if;
      end if;
    end if;
  end loop;

  if jsonb_array_length(conflicts) > 0 then
    return jsonb_build_object('status', 'conflict', 'conflicts', conflicts);
  end if;

  -- 2. Write everything, in order.
  for item in select value from jsonb_array_elements(p_items) loop
    ent := item->>'entity';
    op := item->>'op';
    iid := (item->>'id')::uuid;
    r := coalesce(item->'row', '{}'::jsonb);
    f := item->'fields';
    restore := coalesce((item->>'restore')::boolean, false);

    if op = 'delete' then
      if ent = 'game' then
        if exists (select 1 from public.fg_games where id = iid) and not public.fg_can_access_game(iid) then
          raise exception 'not_a_member' using errcode = '42501';
        end if;
        update public.fg_games set deleted_at = now() where id = iid and deleted_at is null;
      elsif ent = 'match' then
        select m.game_id into gid from public.fg_matches m where m.id = iid;
        if gid is not null then
          if not public.fg_can_access_game(gid) then
            raise exception 'not_a_member' using errcode = '42501';
          end if;
          update public.fg_matches set deleted_at = now() where id = iid and deleted_at is null;
        end if;
      else
        select m.game_id into gid from public.fg_game_members m where m.id = iid;
        if gid is not null then
          if not public.fg_can_access_game(gid) then
            raise exception 'not_a_member' using errcode = '42501';
          end if;
          delete from public.fg_game_members where id = iid;
        end if;
      end if;
      continue;
    end if;

    if ent = 'game' then
      if exists (select 1 from public.fg_games where id = iid) then
        if (f is null or f ? 'name') and char_length(btrim(coalesce(r->>'name', ''))) = 0 then
          raise exception 'name_required';
        end if;
        update public.fg_games g set
          name = case when (f is null or f ? 'name') then btrim(r->>'name') else g.name end,
          type = case when (f is null or f ? 'type') then r->>'type' else g.type end,
          description = case when (f is null or f ? 'description') then coalesce(r->>'description', '') else g.description end,
          deleted_at = case when restore then null else g.deleted_at end
        where g.id = iid;
      else
        if char_length(btrim(coalesce(r->>'name', ''))) = 0 then
          raise exception 'name_required';
        end if;
        insert into public.fg_games (id, created_by, name, type, description)
        values (iid, uid, btrim(r->>'name'), r->>'type', coalesce(r->>'description', ''));
      end if;

    elsif ent = 'member' then
      select u.email into v_email from auth.users u where u.id = uid;
      insert into public.fg_game_members (id, game_id, user_id, email)
      values (iid, (r->>'game_id')::uuid, uid, coalesce(v_email, ''))
      on conflict do nothing;

    else
      -- match
      select m.game_id into gid from public.fg_matches m where m.id = iid;
      if gid is null then
        gid := (r->>'game_id')::uuid;
      end if;
      select g.type into game_type from public.fg_games g where g.id = gid;
      if game_type is null then
        raise exception 'game_not_found';
      end if;

      if exists (select 1 from public.fg_matches where id = iid) then
        update public.fg_matches m set
          played_at = case when (f is null or f ? 'played_at') and r->>'played_at' is not null
                           then (r->>'played_at')::timestamp else m.played_at end,
          deleted_at = case when restore then null else m.deleted_at end
        where m.id = iid;
        if f is null or f ? 'scores' then
          perform public.fg_write_match_scores(iid, gid, game_type, r->'scores');
        end if;
      else
        insert into public.fg_matches (id, game_id, played_at, created_by)
        values (iid, gid, coalesce((r->>'played_at')::timestamp, now() at time zone 'utc'), uid);
        perform public.fg_write_match_scores(iid, gid, game_type, r->'scores');
      end if;
    end if;

    -- The updated_at the server gave the row, so the app's next edit starts from it.
    if ent = 'game' then
      select updated_at into stamp from public.fg_games where id = iid;
    elsif ent = 'match' then
      select updated_at into stamp from public.fg_matches where id = iid;
    else
      stamp := null;
    end if;
    if stamp is not null then
      stamps := stamps || jsonb_build_object(
        iid::text, to_char(stamp at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
    end if;
  end loop;

  insert into public.fg_applied_actions (id, user_id) values (p_action_id, uid);
  return jsonb_build_object('status', 'applied', 'updatedAt', stamps);
end;
$$;

revoke all on function public.fg_apply_action(uuid, jsonb) from public, anon;
grant execute on function public.fg_apply_action(uuid, jsonb) to authenticated;

notify pgrst, 'reload schema';
