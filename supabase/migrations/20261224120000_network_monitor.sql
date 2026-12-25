-- Network Monitor: the networks you own and the devices seen on them.
--
-- nm_networks: one row per network (gateway MAC plus subnet tell two networks apart).
-- nm_devices: one row per physical device, identified by its MAC on this account.
--   The name, brand and owner are yours; the scanner never overwrites them.
-- nm_network_devices: which device was seen on which network, and when.
--   A device is online when its last_seen matches the network's last_scanned_at,
--   which is the time of the most recent scan. Anything older is offline.
--
-- Every row belongs to the user that wrote it (user_id = auth.uid()) and row level
-- security keeps each account to its own rows.

create table public.nm_networks (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name text not null default '',
  ssid text,
  subnet text not null,
  gateway_ip inet not null,
  gateway_mac text not null,
  created_at timestamptz not null default now(),
  last_scanned_at timestamptz,
  unique (user_id, gateway_mac, subnet)
);

create table public.nm_devices (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  mac text not null,
  name text not null default '',
  brand text not null default '',
  owner text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, mac)
);

create table public.nm_network_devices (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  network_id uuid not null references public.nm_networks (id) on delete cascade,
  device_id uuid not null references public.nm_devices (id) on delete cascade,
  ip inet,
  hostname text,
  first_seen timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  primary key (network_id, device_id)
);

create index nm_network_devices_device_id_idx on public.nm_network_devices (device_id);

alter table public.nm_networks enable row level security;
alter table public.nm_devices enable row level security;
alter table public.nm_network_devices enable row level security;

create policy "nm_networks: own rows" on public.nm_networks
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

create policy "nm_devices: own rows" on public.nm_devices
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

create policy "nm_network_devices: own rows" on public.nm_network_devices
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());
