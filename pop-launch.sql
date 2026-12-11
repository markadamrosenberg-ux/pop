-- Popadop launch safety (11 Dec 2026).
-- Paste all of this into Supabase > SQL Editor > New query, then press Run. Safe to run again.
--
-- 1. Rude names are refused when joining or changing name (checked here, so it can't be skipped).
-- 2. Players can report a name. Three different players reporting the same name takes it off the ladder.
-- 3. Players can delete their own profile (name, scores, friends, play stats) from inside the game.
-- 4. The ladder only accepts scores that grow at a believable speed. A faked jump is held back and
--    flagged; an honest player is never refused, at worst their new best shows a little later.
-- 5. Scores over 5,000,000 are refused outright.

-- ---------- 1. the name filter ----------
create or replace function public.pop_name_bad(p_name text)
returns boolean language plpgsql immutable set search_path = public as $$
declare
  raw   text := lower(coalesce(p_name, ''));
  flat  text;   -- letters only, look-alike numbers turned into letters, repeats squashed (fuuuck -> fuck)
  words text[];
  w     text;
  -- bad anywhere inside the name
  inside text[] := array['fuck','fck','phuck','shit','cunt','nigger','nigga','faggot','fagot','whore','slut','bitch','bastard',
                         'wank','twat','raping','penis','vagina','pussy','dildo','porn','hitler','jizz','retard','asshole',
                         'arsehole','dickhead','bollock','motherf','pedo','paedo','molest','tranny','spastic','cumshot','blowjob',
                         'handjob','incest','bellend','knobhead','wetback','beaner','raghead','towelhead','terrorist','killyourself'];
  -- bad only as a whole word (so Cassie, Dickens, Hancock, Essex, Nazir, Fukuda, therapist are fine)
  whole  text[] := array['ass','arse','tit','tits','titty','cum','cock','dick','sex','anal','anus','fag','fags','homo','dyke','coon','spic',
                         'chink','kike','gook','rape','rapist','piss','hoe','hoes','boob','boobs','nob','knob','prick','milf','nazi','nazis',
                         'nude','nudes','naked','tosser','slag','skank','thot','nonce','fuk','boner','horny','semen','clit','heil','jihad',
                         'suicide','kys'];
begin
  flat := translate(raw, '013457@$!|', 'oieastasii');
  flat := regexp_replace(flat, '[^a-z ]', '', 'g');
  flat := regexp_replace(flat, '([a-z])\1+', '\1', 'g');
  foreach w in array inside loop
    if position(regexp_replace(w, '([a-z])\1+', '\1', 'g') in replace(flat, ' ', '')) > 0 then return true; end if;
  end loop;
  words := regexp_split_to_array(btrim(flat), '\s+');
  foreach w in array whole loop
    if regexp_replace(w, '([a-z])\1+', '\1', 'g') = any(words) then return true; end if;
  end loop;
  return false;
end $$;

-- joining and renaming now refuse rude names ('bad_name', which the game already understands)
create or replace function public.pop_register(p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  nm  text := public.pop_clean_name(p_name);
  tok text := encode(extensions.gen_random_bytes(24), 'hex');
  pid uuid; got text; tries int := 0;
begin
  if char_length(nm) < 2 or char_length(nm) > 20 then raise exception 'bad_name'; end if;
  if public.pop_name_bad(nm) then raise exception 'bad_name'; end if;
  if (select count(*) from public.players where created_at > now() - interval '1 minute') >= 30 then
    raise exception 'busy';
  end if;
  loop
    got := public.pop_free_name(nm);
    begin
      insert into public.players (name, token_hash)
      values (got, encode(extensions.digest(tok, 'sha256'), 'hex'))
      returning id into pid;
      exit;
    exception when unique_violation then
      tries := tries + 1; if tries > 5 then raise; end if;
    end;
  end loop;
  return json_build_object('id', pid, 'token', tok, 'name', got, 'asked', nm);
end $$;

create or replace function public.pop_rename(p_id uuid, p_token text, p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me public.players; nm text := public.pop_clean_name(p_name); got text; tries int := 0;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  if char_length(nm) < 2 or char_length(nm) > 20 then raise exception 'bad_name'; end if;
  if public.pop_name_bad(nm) then raise exception 'bad_name'; end if;
  loop
    got := public.pop_free_name(nm, me.id);
    begin
      update public.players set name = got where id = me.id;
      exit;
    exception when unique_violation then
      tries := tries + 1; if tries > 5 then raise; end if;
    end;
  end loop;
  return public.pop_board(p_id, p_token);
end $$;

grant execute on function public.pop_register(text) to anon, authenticated;
grant execute on function public.pop_rename(uuid, text, text) to anon, authenticated;

-- ---------- 2. reporting a name ----------
create table if not exists public.player_reports (
  reporter uuid not null references public.players(id) on delete cascade,
  target   uuid not null references public.players(id) on delete cascade,
  name     text,
  at       timestamptz not null default now(),
  primary key (reporter, target)
);
alter table public.player_reports enable row level security;
revoke all on table public.player_reports from anon, authenticated;

create or replace function public.pop_report(p_id uuid, p_token text, p_target uuid)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me public.players; them public.players; n int;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  select * into them from public.players where id = p_target;
  if them.id is null or them.id = me.id then return json_build_object('ok', false); end if;
  if (select count(*) from public.player_reports where reporter = me.id and at > now() - interval '1 day') >= 20 then raise exception 'slow_down'; end if;
  insert into public.player_reports (reporter, target, name) values (me.id, them.id, them.name) on conflict do nothing;
  select count(*) into n from public.player_reports where target = them.id and name = them.name;
  if n >= 3 and not coalesce(them.is_admin, false) then update public.players set hidden = true where id = them.id; end if;
  return json_build_object('ok', true);
end $$;
revoke all on function public.pop_report(uuid, text, uuid) from public;
grant execute on function public.pop_report(uuid, text, uuid) to anon, authenticated;

-- for Mark (admin only): recent reports, newest first
create or replace function public.pop_reports(p_id uuid, p_token text)
returns json language plpgsql stable security definer set search_path = public, extensions as $$
declare me public.players;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null or not coalesce(me.is_admin, false) then raise exception 'not_admin'; end if;
  return coalesce((select json_agg(json_build_object('name', r.name, 'now', p.name, 'hidden', p.hidden, 'reports', r.n, 'last', r.last) order by r.last desc)
    from (select target, name, count(*) n, max(at) last from public.player_reports group by target, name) r join public.players p on p.id = r.target), '[]'::json);
end $$;
revoke all on function public.pop_reports(uuid, text) from public;
grant execute on function public.pop_reports(uuid, text) to anon, authenticated;

-- ---------- 3. deleting your own profile ----------
create or replace function public.pop_delete_me(p_id uuid, p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me public.players;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  delete from public.friendships where a = me.id or b = me.id;
  begin delete from public.play_days where player_id = me.id; exception when undefined_column or undefined_table then null; end;
  begin delete from public.player_aliases where player_id = me.id; exception when undefined_column or undefined_table then null; end;
  delete from public.player_reports where reporter = me.id or target = me.id;
  delete from public.players where id = me.id;
  return json_build_object('ok', true);
end $$;
revoke all on function public.pop_delete_me(uuid, text) from public;
grant execute on function public.pop_delete_me(uuid, text) to anon, authenticated;

-- ---------- 4. believable scores only ----------
-- Each player has an allowance of points the ladder will take. It refills at 500 points a second of real time
-- (30,000 a minute), up to 1,000,000. A new best can only rise by what's in the allowance; anything more waits,
-- and the attempt is counted in "flagged". New players start with 150,000; everyone already playing starts full.
alter table public.players add column if not exists allow_pts integer;
alter table public.players add column if not exists allow_at timestamptz;
alter table public.players add column if not exists flagged integer not null default 0;
update public.players set allow_pts = 1000000, allow_at = now() where allow_pts is null;
alter table public.players alter column allow_pts set default 150000;
alter table public.players alter column allow_at set default now();

create or replace function public.pop_score(p_id uuid, p_token text, p_score integer, p_new_games integer default 0, p_game integer default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  me public.players; wk date := public.pop_week(); g integer := coalesce(p_game, 0);
  rate constant integer := 500; cap constant integer := 1000000;
  allow bigint; inc bigint; score integer := p_score; held boolean := false;
begin
  select * into me from public.pop_me(p_id, p_token);
  if me.id is null then raise exception 'unknown_player'; end if;
  if p_score is null or p_score < 0 or p_score > 5000000 then raise exception 'bad_score'; end if;
  if g < 0 or g > 5000000 then raise exception 'bad_score'; end if;
  if me.last_submit is not null and me.last_submit > now() - interval '2 seconds' then raise exception 'slow_down'; end if;
  allow := least(cap, coalesce(me.allow_pts, 150000)::bigint + floor(rate * extract(epoch from now() - coalesce(me.allow_at, me.created_at))));
  inc := greatest(0, p_score - me.best);
  if inc > allow then held := true; score := me.best + allow::integer; inc := allow; end if;
  g := least(g, greatest(score, me.best));
  update public.players set
    games = games + greatest(0, least(coalesce(p_new_games, 0), 20)),
    last_submit = now(),
    allow_pts = (allow - inc)::integer, allow_at = now(),
    flagged = flagged + case when held then 1 else 0 end,
    best = greatest(best, score),
    best_at = case when score > best then now() else best_at end,
    week_at = case when g > 0 and g > (case when week_of = wk then week_best else 0 end) then now() else week_at end,
    week_best = case when g <= 0 then week_best when week_of = wk then greatest(week_best, g) else g end,
    week_of = case when g <= 0 then week_of else wk end
  where id = me.id;
  return public.pop_board(p_id, p_token);
end $$;
revoke all on function public.pop_score(uuid, text, integer, integer, integer) from public;
grant execute on function public.pop_score(uuid, text, integer, integer, integer) to anon, authenticated;

-- ---------- 5. show me: any names already on the ladder that the filter would now refuse ----------
select name, best, hidden from public.players where public.pop_name_bad(name) order by best desc;
