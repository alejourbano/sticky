-- Sticky: invitaciones para compartir tareas.
-- Pegar todo en Supabase → SQL Editor → Run. Se corre una sola vez (si se corre de nuevo no pasa nada).
-- Quien recibe una tarea compartida tiene que aceptarla, y elige en qué área de las suyas la guarda.

create table if not exists public.compartidos(
  item_id text not null references public.items(id) on delete cascade,
  miembro uuid not null references auth.users on delete cascade,
  estado text not null default 'pendiente' check (estado in ('pendiente','aceptada','rechazada')),
  titulo_id text,                                  -- área de quien recibe
  creado timestamptz not null default now(),
  respondido timestamptz,                          -- cuándo aceptó o rechazó (para avisarle al dueño)
  primary key(item_id, miembro)
);
alter table public.compartidos add column if not exists respondido timestamptz;
alter table public.compartidos enable row level security;

-- Cuando quien recibe acepta o rechaza, se anota la hora (la campanita del dueño lo muestra)
create or replace function public.compartidos_respondido() returns trigger
language plpgsql as $$
begin
  if new.estado is distinct from old.estado then new.respondido := now(); end if;
  return new;
end $$;
drop trigger if exists compartidos_respuesta on public.compartidos;
create trigger compartidos_respuesta before update on public.compartidos
  for each row execute function public.compartidos_respondido();

-- Ayudantes para los permisos (consultan sin pasar por los permisos de fila, así las tablas no se llaman entre sí)
create or replace function public.es_duenio(i text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.items where id = i and owner = auth.uid())
$$;
create or replace function public.es_miembro(i text, con_pendiente boolean) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.compartidos where item_id = i and miembro = auth.uid()
    and (estado = 'aceptada' or (con_pendiente and estado = 'pendiente')))
$$;

-- Invitaciones: el dueño invita o quita; quien recibe acepta, rechaza o se va
drop policy if exists "compartidos ver" on public.compartidos;
drop policy if exists "compartidos invitar" on public.compartidos;
drop policy if exists "compartidos responder" on public.compartidos;
drop policy if exists "compartidos quitar" on public.compartidos;
create policy "compartidos ver" on public.compartidos for select to authenticated
  using (miembro = auth.uid() or public.es_duenio(item_id));
create policy "compartidos invitar" on public.compartidos for insert to authenticated
  with check (public.es_duenio(item_id) and estado = 'pendiente' and titulo_id is null and miembro <> auth.uid());
create policy "compartidos responder" on public.compartidos for update to authenticated
  using (miembro = auth.uid()) with check (miembro = auth.uid());
create policy "compartidos quitar" on public.compartidos for delete to authenticated
  using (miembro = auth.uid() or public.es_duenio(item_id));
grant select, insert, delete on public.compartidos to authenticated;
grant update (estado, titulo_id) on public.compartidos to authenticated;

-- Tareas: quien recibe la ve mientras la invitación espera respuesta, y la puede cambiar recién al aceptarla
drop policy if exists "items ver" on public.items;
drop policy if exists "items cambiar" on public.items;
create policy "items ver" on public.items for select to authenticated
  using (owner = auth.uid() or public.es_miembro(id, true));
create policy "items cambiar" on public.items for update to authenticated
  using (owner = auth.uid() or public.es_miembro(id, false))
  with check (owner = auth.uid() or public.es_miembro(id, false));

-- Lo que ya estaba compartido queda aceptado
insert into public.compartidos(item_id, miembro, estado)
  select i.id, m, 'aceptada' from public.items i cross join lateral unnest(i.miembros) m
  where exists(select 1 from auth.users u where u.id = m)
  on conflict do nothing;

-- Tiempo real: las invitaciones llegan sin recargar
do $$ begin
  alter publication supabase_realtime add table public.compartidos;
exception when duplicate_object then null;
end $$;
