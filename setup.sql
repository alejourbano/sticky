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
