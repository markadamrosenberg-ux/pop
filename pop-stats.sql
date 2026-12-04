-- Popadop stats (4 Dec 2026, with frames, lines, golden balls, pins, stars, free moves, Keep goings and perfect clears).
-- Paste all of this into Supabase > SQL Editor > New query, then press Run. Safe to run again.
--
-- * Each phone reports how long it was actually played (screen on, game going, touched in the last minute)
--   and how many games it finished. Stored as one row per player per day (Sydney time).
-- * Weeks run Monday to Sunday, Sydney time, the same as the weekly ladder.
-- * Everyone can see the totals, their own week and their friends' weeks.
--   Only admins (Mark) can see every player's week. Make yourself admin with the last line.

create table if not exists public.play_days (
  player_id uuid not null references public.players(id) on delete cascade,
  day       date not null,
  seconds   integer not null default 0,
  games     integer not null default 0,
  primary key (player_id, day)
);
create index if not exists play_days_day_idx on public.play_days (day);
alter table public.play_days enable row level security;
revoke all on table public.play_days from anon, authenticated;

alter table public.players add column if not exists is_admin boolean not null default false;
-- frames, lines, golden balls, pins, stars, free moves, Keep goings, perfect clears: one number per name
alter table public.play_days add column if not exists counts jsonb not null default '{}'::jsonb;

create or replace function public.pop_today() returns date language sql stable set search_path = public as $$
  select (now() at time zone 'Australia/Sydney')::date
$$;

-- A phone reports play time, finished games and the counters since its last report.
drop function if exists public.pop_play(uuid, text, integer, integer);
create or replace function public.pop_play(p_id uuid, p_token text, p_seconds integer, p_games integer, p_counts jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare me public.players; s integer; g integer; c jsonb;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  s := greatest(0, least(coalesce(p_seconds, 0), 3600));   -- at most an hour per report
  g := greatest(0, least(coalesce(p_games, 0), 20));
  -- only the known counters, each a whole number between 0 and 500 per report
  select coalesce(jsonb_object_agg(key, least(500, greatest(0, (value #>> '{}')::numeric::integer))), '{}'::jsonb) into c
  from jsonb_each(case when jsonb_typeof(p_counts) = 'object' then p_counts else '{}'::jsonb end)
  where key in ('frames', 'lines', 'golds', 'pins', 'stars', 'moves', 'rescues', 'perfects') and jsonb_typeof(value) = 'number';
  if s = 0 and g = 0 and c = '{}'::jsonb then return; end if;
  insert into public.play_days (player_id, day, seconds, games, counts) values (me.id, public.pop_today(), s, g, c)
  on conflict (player_id, day) do update set
    seconds = least(86400, public.play_days.seconds + excluded.seconds),
    games = public.play_days.games + excluded.games,
    counts = (select coalesce(jsonb_object_agg(k, coalesce((public.play_days.counts ->> k)::integer, 0) + coalesce((excluded.counts ->> k)::integer, 0)), '{}'::jsonb)
              from (select jsonb_object_keys(public.play_days.counts) as k union select jsonb_object_keys(excluded.counts)) ks);
end $$;

-- The stats page. Without an id and key you still get the totals.
create or replace function public.pop_stats(p_id uuid default null, p_token text default null)
returns json language plpgsql stable security definer set search_path = public, extensions as $$
declare me public.players; wk date; prev date; res json;
begin
  if p_id is not null then select * into me from public.pop_me(p_id, p_token); end if;
  -- stats are for the admin only (Mark): everyone else just hears 'not admin'
  if not coalesce(me.is_admin, false) then return json_build_object('admin', false); end if;
  wk := (date_trunc('week', now() at time zone 'Australia/Sydney'))::date;
  prev := wk - 7;
  with d as (select pd.* from public.play_days pd join public.players p on p.id = pd.player_id where not p.hidden),
  weeks as (
    select (date_trunc('week', day))::date as w, count(distinct player_id) as players, sum(games) as games, sum(seconds) as seconds
    from d where day >= wk - 7 * 7 group by 1
  ),
  per as (
    select player_id,
      sum(case when day >= wk then games else 0 end) as g_this, sum(case when day >= wk then seconds else 0 end) as s_this,
      sum(case when day >= prev and day < wk then games else 0 end) as g_last, sum(case when day >= prev and day < wk then seconds else 0 end) as s_last,
      max(day) as last_day
    from d where day >= prev group by player_id
  ),
  mine as (select f.b as id from public.friendships f where f.a = me.id union select f.a from public.friendships f where f.b = me.id)
  select json_build_object(
    'week', wk,
    'weeks', coalesce((select json_agg(json_build_object('w', w, 'players', players, 'games', games, 'seconds', seconds) order by w) from weeks), '[]'::json),
    'newThis', (select count(*) from public.players where not hidden and created_at >= (wk::timestamp at time zone 'Australia/Sydney')),
    'newLast', (select count(*) from public.players where not hidden and created_at >= (prev::timestamp at time zone 'Australia/Sydney') and created_at < (wk::timestamp at time zone 'Australia/Sydney')),
    'counts', (select coalesce(jsonb_object_agg(key, total), '{}'::jsonb) from (select e.key, sum((e.value #>> '{}')::integer) as total from d, jsonb_each(d.counts) e where d.day >= wk group by e.key) x),
    'countsLast', (select coalesce(jsonb_object_agg(key, total), '{}'::jsonb) from (select e.key, sum((e.value #>> '{}')::integer) as total from d, jsonb_each(d.counts) e where d.day >= prev and d.day < wk group by e.key) x),
    'allPlayers', (select count(*) from public.players where not hidden),
    'allGames', (select coalesce(sum(games), 0) from public.players where not hidden),
    -- every player, from before daily tracking began: total games, when they joined, when they last finished a game
    'players', (select coalesce(json_agg(json_build_object('name', name, 'games', games, 'joined', created_at, 'last', last_submit) order by last_submit desc nulls last), '[]'::json) from public.players where not hidden),
    'me', case when me.id is null then null else (select json_build_object('g_this', coalesce(g_this, 0), 's_this', coalesce(s_this, 0), 'g_last', coalesce(g_last, 0), 's_last', coalesce(s_last, 0)) from (select 1) x left join per on per.player_id = me.id) end,
    'admin', coalesce(me.is_admin, false),
    'rows', case when me.id is null then '[]'::json else coalesce((
      select json_agg(json_build_object('name', p.name, 'you', p.id = me.id, 'g_this', per.g_this, 's_this', per.s_this, 'g_last', per.g_last, 's_last', per.s_last, 'last', per.last_day, 'total', p.games)
        order by per.s_this desc, per.s_last desc)
      from per join public.players p on p.id = per.player_id
      where not p.hidden and (me.is_admin or p.id = me.id or p.id in (select id from mine))
    ), '[]'::json) end
  ) into res;
  return res;
end $$;

grant execute on function public.pop_play(uuid, text, integer, integer, jsonb) to anon, authenticated;
grant execute on function public.pop_stats(uuid, text) to anon, authenticated;

-- Make Mark an admin (sees every player's week). Change the name if yours is different on the ladder.
update public.players set is_admin = true where name = 'Mark R2';
