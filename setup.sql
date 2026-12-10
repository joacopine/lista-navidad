-- Regalos de Navidad: pegar completo en Supabase > SQL Editor > Run
-- Fecha desde la cual cada persona puede ver quién le compró qué: 2026-12-26
-- (para cambiarla, edita la función revelado() más abajo y vuelve a ejecutar)

create table if not exists public.gifts (
  id uuid primary key default gen_random_uuid(),
  persona text not null,
  titulo text not null,
  descripcion text,
  precio numeric,
  link text,
  created_at timestamptz not null default now()
);

create table if not exists public.marks (
  gift_id uuid primary key references public.gifts(id) on delete cascade,
  buyer text not null,
  created_at timestamptz not null default now()
);

-- Cerramos las tablas: desde internet nadie puede leerlas ni escribirlas directamente.
-- Solo se puede pasar por las funciones de abajo, que esconden las marcas al dueño.
alter table public.gifts enable row level security;
alter table public.marks enable row level security;
revoke all on public.gifts from anon, authenticated;
revoke all on public.marks from anon, authenticated;

create or replace function public.revelado()
returns boolean
language sql stable
set search_path = public
as $$
  select (now() at time zone 'America/Santiago')::date >= date '2026-12-26';
$$;

create or replace function public.norm(t text)
returns text
language sql immutable
set search_path = public
as $$
  select translate(lower(trim(coalesce(t, ''))), 'áéíóúüñ', 'aeiouun');
$$;

create or replace function public.personas()
returns setof text
language sql stable security definer
set search_path = public
as $$
  select persona from public.gifts group by persona order by min(created_at);
$$;

create or replace function public.obtener(quien text)
returns table (
  id uuid, persona text, titulo text, descripcion text,
  precio numeric, link text, propio boolean, comprado_por text
)
language sql stable security definer
set search_path = public
as $$
  select g.id, g.persona, g.titulo, g.descripcion, g.precio, g.link,
         public.norm(g.persona) = public.norm(quien) as propio,
         case
           when public.norm(g.persona) = public.norm(quien) and not public.revelado() then null
           else m.buyer
         end as comprado_por
  from public.gifts g
  left join public.marks m on m.gift_id = g.id
  order by g.created_at;
$$;

-- Devuelve '' si todo salió bien, o un aviso para mostrar en pantalla
create or replace function public.marcar(gift uuid, quien text, comprado boolean)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  nombre text := left(trim(coalesce(quien, '')), 40);
  dueno text;
  actual text;
begin
  if nombre = '' then return 'Falta tu nombre.'; end if;
  select persona into dueno from public.gifts where id = gift;
  if dueno is null then return 'Ese regalo ya no existe. Actualiza la página.'; end if;
  if public.norm(dueno) = public.norm(nombre) then return 'No puedes marcar regalos de tu propia lista.'; end if;

  if comprado then
    insert into public.marks (gift_id, buyer) values (gift, nombre)
    on conflict (gift_id) do nothing;
    select buyer into actual from public.marks where gift_id = gift;
    if actual <> nombre then return 'Ojo: ' || actual || ' ya lo había marcado.'; end if;
  else
    -- cada persona solo puede desmarcar lo que marcó ella
    delete from public.marks where gift_id = gift and buyer = nombre;
  end if;
  return '';
end;
$$;

revoke all on function public.personas() from public;
revoke all on function public.obtener(text) from public;
revoke all on function public.marcar(uuid, text, boolean) from public;
grant execute on function public.personas() to anon;
grant execute on function public.obtener(text) to anon;
grant execute on function public.marcar(uuid, text, boolean) to anon;

-- Ejemplo para cargar regalos (bórralo o cámbialo; "persona" debe escribirse siempre igual):
-- insert into public.gifts (persona, titulo, descripcion, precio, link) values
--   ('Joaquín', 'Audífonos', 'Color negro', 50000, 'https://example.com');
