-- Network Monitor: an icon for each network, picked from a fixed list in the app
-- (home, work, travel, hotel, and so on). The value is an SF Symbol name.
alter table public.nm_networks
  add column icon text not null default 'wifi';
