-- (12 Dec 2026, Mark) leave Mark's own play out of the stats. Already run in Supabase.
alter table public.players add column if not exists no_stats boolean not null default false;
update public.players set no_stats = true where name in ('Mark R', 'Mark R (old)', 'Mark N');
do $do$
declare d text := pg_get_functiondef('public.pop_stats'::regproc); n0 int;
begin
  n0 := length(d);
  d := replace(d, 'join public.players p on p.id = pd.player_id where not p.hidden', 'join public.players p on p.id = pd.player_id where not p.hidden and not p.no_stats');
  d := replace(d, 'from public.players where not hidden', 'from public.players where not hidden and not no_stats');
  d := replace(d, 'where not p.hidden and (me.is_admin', 'where not p.hidden and not p.no_stats and (me.is_admin');
  if length(d) = n0 then raise exception 'nothing replaced'; end if;
  execute d;
end $do$;
