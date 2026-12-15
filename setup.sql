-- Sticky: pegar todo en Supabase → SQL Editor → Run

create table if not exists public.perfiles(
  id uuid primary key references auth.users on delete cascade,
  email text unique not null,
  nombre text not null default ''
);
create table if not exists public.titulos(
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  id text not null,
  data jsonb not null default '{}',
  primary key(owner,id)
);
create table if not exists public.items(
  id text primary key,
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  miembros uuid[] not null default '{}',
  data jsonb not null default '{}',
  actualizado timestamptz not null default now()
);
create table if not exists public.config(
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  id text not null,
  data jsonb not null default '{}',
  primary key(owner,id)
);

alter table public.perfiles enable row level security;
alter table public.titulos enable row level security;
alter table public.items enable row level security;
alter table public.config enable row level security;

create policy "perfiles leer" on public.perfiles for select to authenticated using (true);
create policy "perfiles propio" on public.perfiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

create policy "titulos propios" on public.titulos for all to authenticated using (owner = auth.uid()) with check (owner = auth.uid());
create policy "config propia" on public.config for all to authenticated using (owner = auth.uid()) with check (owner = auth.uid());

create policy "items ver" on public.items for select to authenticated using (owner = auth.uid() or auth.uid() = any(miembros));
create policy "items crear" on public.items for insert to authenticated with check (owner = auth.uid());
create policy "items cambiar" on public.items for update to authenticated using (owner = auth.uid() or auth.uid() = any(miembros)) with check (owner = auth.uid() or auth.uid() = any(miembros));
create policy "items borrar" on public.items for delete to authenticated using (owner = auth.uid());

grant usage on schema public to authenticated;
grant select, update on public.perfiles to authenticated;
grant select, insert, update, delete on public.titulos, public.items, public.config to authenticated;

-- Solo el dueño cambia el dueño o con quién se comparte
create or replace function public.items_guardia() returns trigger language plpgsql as $$
begin
  if new.owner <> old.owner then raise exception 'No se puede cambiar el dueño'; end if;
  if auth.uid() <> old.owner and new.miembros is distinct from old.miembros then raise exception 'Solo el dueño puede compartir'; end if;
  new.actualizado := now();
  return new;
end $$;
drop trigger if exists items_guardia on public.items;
create trigger items_guardia before update on public.items for each row execute function public.items_guardia();

-- Perfil automático al crear la cuenta
create or replace function public.nuevo_usuario() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfiles(id,email,nombre) values (new.id, lower(new.email), coalesce(new.raw_user_meta_data->>'nombre',''))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists nuevo_usuario on auth.users;
create trigger nuevo_usuario after insert on auth.users for each row execute function public.nuevo_usuario();

-- Tiempo real
alter publication supabase_realtime add table public.titulos, public.items, public.config;

-- ---- Compartir con invitación (mismo contenido que compartir.sql)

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
