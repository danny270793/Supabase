-- wallet_apply_action merges edits field by field, last write wins per field, and
-- refuses only real inconsistencies.
--
-- Before: any change to a row that the app had not seen was refused as a conflict,
-- even when it only changed another field, or when it was the same device.
-- Now:
-- * An update sends `fields`, the columns the user changed. Only those columns are
--   written, so an edit of the amount does not undo an edit of the description made
--   elsewhere. The newest write wins per field.
-- * A row deleted on the server cannot be edited: that is an inconsistency, and the
--   action comes back as `conflict` with the ids, and nothing is written.
-- * A delete always wins; deleting a row twice is harmless.
-- * The `base` (the updatedAt last seen) is no longer compared with the value: it is
--   still accepted and ignored, so older clients keep working.
-- An item with `restore: true` is the user's "keep mine" on a row deleted elsewhere: it
-- is written and comes back alive, instead of being refused again.
-- The updatedAt returned per written row is kept (see the previous migration).

create or replace function public.wallet_apply_action(p_action_id uuid, p_items jsonb)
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
  owner uuid;
  is_deleted timestamptz;
  conflicts jsonb := '[]'::jsonb;
  tbl text;
  stamps jsonb := '{}'::jsonb;
  stamp timestamptz;
  exists_row boolean;
begin
  if uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;

  if exists (select 1 from public.wallet_applied_actions where id = p_action_id and "userId" = uid) then
    return jsonb_build_object('status', 'duplicate');
  end if;

  -- 1. Inconsistencies only: editing a row that was deleted elsewhere. Nothing is written.
  for item in select value from jsonb_array_elements(p_items) loop
    if item->>'op' <> 'upsert' then continue; end if;
    tbl := case item->>'entity' when 'credit' then 'wallet_credits' else 'wallet_transactions' end;
    execute format('select "userId", "deletedAt" from public.%I where id = $1', tbl)
      into owner, is_deleted using (item->>'id')::uuid;
    if owner is null then continue; end if;
    if owner <> uid then
      raise exception 'row belongs to another user' using errcode = '42501';
    end if;
    if is_deleted is not null and not coalesce((item->>'restore')::boolean, false) then
      conflicts := conflicts || to_jsonb(item->>'id');
    end if;
  end loop;

  if jsonb_array_length(conflicts) > 0 then
    return jsonb_build_object('status', 'conflict', 'conflicts', conflicts);
  end if;

  -- 2. Write everything, in order.
  for item in select value from jsonb_array_elements(p_items) loop
    r := item->'row';
    f := item->'fields';

    if item->>'op' = 'delete' then
      tbl := case item->>'entity' when 'credit' then 'wallet_credits' else 'wallet_transactions' end;
      execute format(
        'update public.%I set "deletedAt" = now() where id = $1 and "userId" = $2 and "deletedAt" is null', tbl)
        using (item->>'id')::uuid, uid;

    elsif item->>'entity' = 'credit' then
      if exists (select 1 from public.wallet_credits where id = (item->>'id')::uuid) and f is not null then
        update public.wallet_credits c set
          "transactedAt" = case when f ? 'transactedAt' then (r->>'transactedAt')::timestamptz else c."transactedAt" end,
          "graceMonths" = case when f ? 'graceMonths' then (r->>'graceMonths')::int else c."graceMonths" end,
          "termMonths" = case when f ? 'termMonths' then (r->>'termMonths')::int else c."termMonths" end,
          description = case when f ? 'description' then nullif(r->>'description', '') else c.description end,
          "deletedAt" = case when coalesce((item->>'restore')::boolean, false) then null else c."deletedAt" end
        where c.id = (item->>'id')::uuid and c."userId" = uid;
      else
        insert into public.wallet_credits as c
          (id, "userId", "transactedAt", "graceMonths", "termMonths", description, "deletedAt")
        values (
          (item->>'id')::uuid, uid, (r->>'transactedAt')::timestamptz,
          coalesce((r->>'graceMonths')::int, 0), (r->>'termMonths')::int,
          nullif(r->>'description', ''), (r->>'deletedAt')::timestamptz)
        on conflict (id) do update set
          "transactedAt" = excluded."transactedAt",
          "graceMonths" = excluded."graceMonths",
          "termMonths" = excluded."termMonths",
          description = excluded.description,
          "deletedAt" = excluded."deletedAt";
      end if;

    elsif item->>'entity' = 'transaction' then
      if exists (select 1 from public.wallet_transactions where id = (item->>'id')::uuid) and f is not null then
        update public.wallet_transactions t set
          "accountId" = case when f ? 'accountId' then (r->>'accountId')::uuid else t."accountId" end,
          "cardId" = case when f ? 'cardId' then (r->>'cardId')::uuid else t."cardId" end,
          "categoryId" = case when f ? 'categoryId' then (r->>'categoryId')::uuid else t."categoryId" end,
          "tagId" = case when f ? 'tagId' then (r->>'tagId')::uuid else t."tagId" end,
          "transactedAt" = case when f ? 'transactedAt' then (r->>'transactedAt')::timestamptz else t."transactedAt" end,
          value = case when f ? 'value' then (r->>'value')::numeric else t.value end,
          ignore = case when f ? 'ignore' then (r->>'ignore')::boolean else t.ignore end,
          percentage = case when f ? 'percentage' then (r->>'percentage')::numeric else t.percentage end,
          description = case when f ? 'description' then nullif(r->>'description', '') else t.description end,
          "transferGroupId" = case when f ? 'transferGroupId' then (r->>'transferGroupId')::uuid else t."transferGroupId" end,
          "creditId" = case when f ? 'creditId' then (r->>'creditId')::uuid else t."creditId" end,
          "paidByTransactionId" = case when f ? 'paidByTransactionId' then (r->>'paidByTransactionId')::uuid else t."paidByTransactionId" end,
          "deletedAt" = case when coalesce((item->>'restore')::boolean, false) then null else t."deletedAt" end
        where t.id = (item->>'id')::uuid and t."userId" = uid;
      else
        insert into public.wallet_transactions as t
          (id, "userId", "accountId", "cardId", "categoryId", "tagId", "transactedAt", value, ignore,
           percentage, description, "transferGroupId", "creditId", "paidByTransactionId", "deletedAt")
        values (
          (item->>'id')::uuid, uid,
          (r->>'accountId')::uuid, (r->>'cardId')::uuid, (r->>'categoryId')::uuid, (r->>'tagId')::uuid,
          (r->>'transactedAt')::timestamptz, (r->>'value')::numeric,
          coalesce((r->>'ignore')::boolean, false), coalesce((r->>'percentage')::numeric, 100),
          nullif(r->>'description', ''), (r->>'transferGroupId')::uuid, (r->>'creditId')::uuid,
          (r->>'paidByTransactionId')::uuid, (r->>'deletedAt')::timestamptz)
        on conflict (id) do update set
          "accountId" = excluded."accountId",
          "cardId" = excluded."cardId",
          "categoryId" = excluded."categoryId",
          "tagId" = excluded."tagId",
          "transactedAt" = excluded."transactedAt",
          value = excluded.value,
          ignore = excluded.ignore,
          percentage = excluded.percentage,
          description = excluded.description,
          "transferGroupId" = excluded."transferGroupId",
          "creditId" = excluded."creditId",
          "paidByTransactionId" = excluded."paidByTransactionId",
          "deletedAt" = excluded."deletedAt";
      end if;

    else
      raise exception 'unknown item: %', item using errcode = '22023';
    end if;

    -- The updatedAt the server gave the row, so the app's next edit starts from it.
    if item->>'op' = 'upsert' then
      tbl := case item->>'entity' when 'credit' then 'wallet_credits' else 'wallet_transactions' end;
      execute format('select "updatedAt" from public.%I where id = $1', tbl) into stamp using (item->>'id')::uuid;
      stamps := stamps || jsonb_build_object(
        item->>'id', to_char(stamp at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
    end if;
  end loop;

  insert into public.wallet_applied_actions (id, "userId") values (p_action_id, uid);
  return jsonb_build_object('status', 'applied', 'updatedAt', stamps);
end;
$$;

revoke all on function public.wallet_apply_action(uuid, jsonb) from public;
grant execute on function public.wallet_apply_action(uuid, jsonb) to authenticated;
