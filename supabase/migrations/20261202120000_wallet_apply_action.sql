-- One user action (a deferred purchase, a transfer, a balance adjustment, a card
-- payment...) becomes one call. Every row it touches is written in the same
-- transaction, so either all of it is saved or none of it is.
--
-- The app generates the ids and sends the full rows, so the same action can be
-- sent again after a lost connection without writing anything twice.
--
-- Each item carries `base`: the updatedAt the app last saw on the server. If the
-- server copy changed since then, nothing is written and the ids that changed are
-- returned as conflicts. Sending the same item again without `base` overwrites the
-- server copy ("keep mine").
--
-- Items are applied in array order. Put a credit before the installments that use
-- it, and an installment before the payment that marks it paid.

create table public.wallet_applied_actions (
  id          uuid primary key,
  "userId"    uuid not null references auth.users(id) on delete cascade,
  "appliedAt" timestamptz not null default now()
);

create index wallet_applied_actions_user_id_idx on public.wallet_applied_actions ("userId");

alter table public.wallet_applied_actions enable row level security;

create policy "users can select own applied actions"
  on public.wallet_applied_actions for select
  using (auth.uid() = "userId");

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
  base_ts timestamptz;
  server_ts timestamptz;
  owner uuid;
  conflicts jsonb := '[]'::jsonb;
  tbl text;
begin
  if uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;

  if exists (select 1 from public.wallet_applied_actions where id = p_action_id and "userId" = uid) then
    return jsonb_build_object('status', 'duplicate');
  end if;

  -- 1. Check every item before writing anything.
  for item in select value from jsonb_array_elements(p_items) loop
    if item->>'base' is null then continue; end if;
    base_ts := (item->>'base')::timestamptz;
    tbl := case item->>'entity' when 'credit' then 'wallet_credits' else 'wallet_transactions' end;
    execute format('select "userId", "updatedAt" from public.%I where id = $1', tbl)
      into owner, server_ts using (item->>'id')::uuid;
    if owner is null then continue; end if;
    if owner <> uid then
      raise exception 'row belongs to another user' using errcode = '42501';
    end if;
    if server_ts > base_ts then
      conflicts := conflicts || to_jsonb(item->>'id');
    end if;
  end loop;

  if jsonb_array_length(conflicts) > 0 then
    return jsonb_build_object('status', 'conflict', 'conflicts', conflicts);
  end if;

  -- 2. Write everything.
  for item in select value from jsonb_array_elements(p_items) loop
    r := item->'row';

    if item->>'entity' = 'credit' and item->>'op' = 'upsert' then
      if exists (select 1 from public.wallet_credits where id = (item->>'id')::uuid and "userId" <> uid) then
        raise exception 'row belongs to another user' using errcode = '42501';
      end if;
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

    elsif item->>'entity' = 'transaction' and item->>'op' = 'upsert' then
      if exists (select 1 from public.wallet_transactions where id = (item->>'id')::uuid and "userId" <> uid) then
        raise exception 'row belongs to another user' using errcode = '42501';
      end if;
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

    elsif item->>'op' = 'delete' then
      tbl := case item->>'entity' when 'credit' then 'wallet_credits' else 'wallet_transactions' end;
      execute format(
        'update public.%I set "deletedAt" = now() where id = $1 and "userId" = $2 and "deletedAt" is null', tbl)
        using (item->>'id')::uuid, uid;

    else
      raise exception 'unknown item: %', item using errcode = '22023';
    end if;
  end loop;

  insert into public.wallet_applied_actions (id, "userId") values (p_action_id, uid);
  return jsonb_build_object('status', 'applied');
end;
$$;

revoke all on function public.wallet_apply_action(uuid, jsonb) from public;
grant execute on function public.wallet_apply_action(uuid, jsonb) to authenticated;
