-- GABOTRON : à coller en entier dans Supabase > SQL Editor, puis "Run".
-- Peut être relancé sans danger : aucune donnée n'est effacée.

create table if not exists public.gab_docs (
  user_id uuid        not null default auth.uid() references auth.users (id) on delete cascade,
  c       text        not null check (c in ('recipes','goods','shifts','inventories','orders','logs','settings')),
  id      text        not null check (length(id) between 1 and 200),
  d       jsonb,
  m       bigint      not null,               -- heure de modification sur l'appareil
  x       boolean     not null default false, -- supprimé
  t       timestamptz not null default clock_timestamp(), -- heure de réception
  primary key (user_id, c, id)
);
create index if not exists gab_docs_t on public.gab_docs (user_id, t);

-- Chaque compte ne voit et ne modifie que ses propres lignes.
alter table public.gab_docs enable row level security;
drop policy if exists gab_own on public.gab_docs;
create policy gab_own on public.gab_docs for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);
revoke all on table public.gab_docs from public, anon, authenticated;
grant select, insert, update on table public.gab_docs to authenticated;

-- Envoi : la modification la plus récente gagne. Renvoie les lignes refusées.
create or replace function public.gab_push(rows jsonb) returns jsonb
language plpgsql security invoker set search_path = '' as $$
declare
  me uuid := auth.uid(); r jsonb; mm bigint; res jsonb := '[]'; cur jsonb;
  lim bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint + 60000;
begin
  if me is null then raise exception 'non connecté' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended(me::text, 0));
  for r in select value from jsonb_array_elements(rows) loop
    mm := least((r->>'m')::bigint, lim);
    insert into public.gab_docs as g (user_id, c, id, d, m, x, t)
    values (me, r->>'c', r->>'id', case when coalesce((r->>'x')::boolean, false) then null else r->'d' end, mm, coalesce((r->>'x')::boolean, false), clock_timestamp())
    on conflict (user_id, c, id) do update
      set d = excluded.d, m = excluded.m, x = excluded.x, t = excluded.t where g.m <= excluded.m;
    if not found then
      select jsonb_build_object('c', g.c, 'id', g.id, 'd', g.d, 'm', g.m, 'x', g.x) into cur
        from public.gab_docs g where g.user_id = me and g.c = r->>'c' and g.id = r->>'id';
      res := res || jsonb_build_array(cur);
    end if;
  end loop;
  return res;
end $$;

-- Réception : tout ce qui est arrivé depuis la dernière fois.
create or replace function public.gab_pull(since timestamptz, n int default 40) returns jsonb
language sql stable security invoker set search_path = '' as $$
  with q as (select * from public.gab_docs where user_id = (select auth.uid()) and t > since order by t limit least(greatest(n, 1), 200))
  select jsonb_build_object('t', (select max(t) from q), 'n', (select count(*) from q),
    'rows', coalesce((select jsonb_agg(jsonb_build_object('c', c, 'id', id, 'd', d, 'm', m, 'x', x) order by t) from q), '[]'::jsonb));
$$;

revoke all on function public.gab_push(jsonb) from public, anon, authenticated;
revoke all on function public.gab_pull(timestamptz, int) from public, anon, authenticated;
grant execute on function public.gab_push(jsonb) to authenticated;
grant execute on function public.gab_pull(timestamptz, int) to authenticated;
notify pgrst, 'reload schema';
