-- Pop weekly ladder (1 Dec 2026).
-- Paste all of this into Supabase > SQL Editor > New query, then press Run. Safe to run again.
--
-- * Every player gets a best score for this week, alongside their all-time best.
-- * The week starts Monday 12am Sydney time. A new week starts everyone at zero; all-time bests are untouched.
-- * Phones send the score of each finished game. Older versions of the game keep working (they just don't add to the week).
-- * The World and Friends ladders both come back with a "week" view as well as the all-time one.

-- 1. this week's best for each player
alter table public.players add column if not exists week_best integer not null default 0;
alter table public.players add column if not exists week_of date;
alter table public.players add column if not exists week_at timestamptz;
create index if not exists players_week_idx on public.players (week_of, week_best desc) where not hidden;

-- the Monday (Sydney time) that this week started
create or replace function public.pop_week() returns date language sql stable set search_path = public as $$
  select (date_trunc('week', now() at time zone 'Australia/Sydney'))::date
$$;

-- 2. sending a score: p_game is the score of the game just finished (counts for this week)
drop function if exists public.pop_score(uuid, text, integer, integer);
create or replace function public.pop_score(p_id uuid, p_token text, p_score integer, p_new_games integer default 0, p_game integer default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me public.players; wk date := public.pop_week(); g integer := coalesce(p_game, 0);
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  if p_score is null or p_score < 0 or p_score > 20000000 then raise exception 'bad_score'; end if;
  if g < 0 or g > 20000000 then raise exception 'bad_score'; end if;
  if me.last_submit is not null and me.last_submit > now() - interval '2 seconds' then raise exception 'slow_down'; end if;
  update public.players set
    games = games + greatest(0, least(coalesce(p_new_games, 0), 20)),
    last_submit = now(),
    best = greatest(best, p_score),
    best_at = case when p_score > best then now() else best_at end,
    week_at = case when g > 0 and g > (case when week_of = wk then week_best else 0 end) then now() else week_at end,
    week_best = case when g <= 0 then week_best when week_of = wk then greatest(week_best, g) else g end,
    week_of = case when g <= 0 then week_of else wk end
  where id = me.id;
  return public.pop_board(p_id, p_token);
end $$;

-- 3. the World ladder: all time (as before) plus this week
create or replace function public.pop_board(p_id uuid, p_token text)
returns json language plpgsql stable security definer set search_path = public, extensions as $$
declare me public.players; out json; wk date := public.pop_week(); mywk integer;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  mywk := case when me.week_of = wk then me.week_best else 0 end;
  with r as (
    select id, name, best,
           rank() over (order by best desc) as rank,
           row_number() over (order by best desc, best_at asc, created_at asc) as rn
    from public.players where not hidden and best > 0
  ), m as (select rn, rank from r where id = me.id),
  w as (
    select id, name, week_best as best,
           rank() over (order by week_best desc) as rank,
           row_number() over (order by week_best desc, week_at asc, created_at asc) as rn
    from public.players where not hidden and week_of = wk and week_best > 0
  ), wm as (select rn, rank from w where id = me.id)
  select json_build_object(
    'me', json_build_object('name', me.name, 'best', me.best, 'rank', (select rank from m), 'games', me.games),
    'total', (select count(*) from r),
    'top', coalesce((select json_agg(json_build_object('id', id, 'rank', rank, 'name', name, 'best', best, 'me', id = me.id) order by rn) from r where rn <= 100), '[]'::json),
    'near', coalesce((select json_agg(json_build_object('id', r.id, 'rank', r.rank, 'name', r.name, 'best', r.best, 'me', r.id = me.id) order by r.rn)
                      from r, m where m.rn > 100 and r.rn between m.rn - 5 and m.rn + 5), '[]'::json),
    'week', json_build_object(
      'starts', wk,
      'ends', ((wk + 7)::timestamp at time zone 'Australia/Sydney'),
      'me', json_build_object('best', mywk, 'rank', (select rank from wm)),
      'total', (select count(*) from w),
      'top', coalesce((select json_agg(json_build_object('id', id, 'rank', rank, 'name', name, 'best', best, 'me', id = me.id) order by rn) from w where rn <= 100), '[]'::json),
      'near', coalesce((select json_agg(json_build_object('id', w.id, 'rank', w.rank, 'name', w.name, 'best', w.best, 'me', w.id = me.id) order by w.rn)
                        from w, wm where wm.rn > 100 and w.rn between wm.rn - 5 and wm.rn + 5), '[]'::json))
  ) into out;
  return out;
end $$;

-- 4. the Friends ladder: each row also carries this week's best (0 if they haven't played this week)
create or replace function public.pop_friends(p_id uuid, p_token text)
returns json language plpgsql stable security definer set search_path = public, extensions as $$
declare me public.players; out json; wk date := public.pop_week();
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  with f as (
    select case when a = me.id then b else a end as id from public.friendships where a = me.id or b = me.id
  ), people as (
    select p.id, p.name, p.best, case when p.week_of = wk then p.week_best else 0 end as wbest, p.id = me.id as you
    from public.players p where p.id = me.id or p.id in (select id from f)
  ), r as (
    select id, name, best, wbest, you, rank() over (order by best desc) as rank, row_number() over (order by best desc, name) as rn from people
  )
  select json_build_object(
    'count', (select count(*) from r),
    'friends', (select count(*) from f),
    'me', (select json_build_object('rank', rank) from r where you),
    'rows', coalesce((select json_agg(json_build_object('id', id, 'name', name, 'best', best, 'wbest', wbest, 'rank', rank, 'you', you) order by rn) from r), '[]'::json)
  ) into out;
  return out;
end $$;

revoke all on function public.pop_score(uuid, text, integer, integer, integer) from public;
grant execute on function public.pop_score(uuid, text, integer, integer, integer) to anon, authenticated;
grant execute on function public.pop_board(uuid, text) to anon, authenticated;
grant execute on function public.pop_friends(uuid, text) to anon, authenticated;
