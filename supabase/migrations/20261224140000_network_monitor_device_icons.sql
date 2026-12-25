-- Network Monitor: an icon for each device, picked from a fixed list in the app
-- (PC, laptop, tablet, phone, and so on). The value is an SF Symbol name.
alter table public.nm_devices
  add column icon text not null default 'cube';
