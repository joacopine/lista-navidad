-- Edición de listas con clave por persona
-- Pegar completo en Supabase > SQL Editor > Run (después de setup.sql). Se puede ejecutar más de una vez.

create extension if not exists pgcrypto with schema extensions;

-- Un regalo "quitado" sigue existiendo si alguien ya lo compró (para no perder la marca)
alter table public.gifts add column if not exists quitado boolean not null default false;

create table if not exists public.claves (
  persona_norm text primary key,
  persona text not null,
  pin_hash text not null,
  intentos int not null default 0,
  bloqueado_hasta timestamptz,
  created_at timestamptz not null default now()
);
alter table public.claves enable row level security;
revoke all on public.claves from anon, authenticated;

-- Poner o cambiar la clave de una persona (solo se puede ejecutar desde el SQL Editor):
--   select public.poner_clave('Eugenio', 'su-clave');
create or replace function public.poner_clave(p_persona text, p_pin text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if length(coalesce(p_pin, '')) < 4 then raise exception 'La clave debe tener al menos 4 caracteres'; end if;
  if trim(coalesce(p_persona, '')) = '' then raise exception 'Falta el nombre de la persona'; end if;
  insert into public.claves (persona_norm, persona, pin_hash)
  values (public.norm(p_persona), trim(p_persona), extensions.crypt(p_pin, extensions.gen_salt('bf')))
  on conflict (persona_norm) do update
    set pin_hash = excluded.pin_hash, intentos = 0, bloqueado_hasta = null;
end;
$$;

-- Devuelve '' si la clave es correcta, o el mensaje de error. 5 fallos seguidos = 10 minutos bloqueado.
create or replace function public.check_pin(quien text, pin text)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  c public.claves%rowtype;
begin
  select * into c from public.claves where persona_norm = public.norm(quien);
  if not found then return 'Esta lista aún no tiene clave. Pídesela a Joaquín.'; end if;
  if c.bloqueado_hasta is not null and c.bloqueado_hasta > now() then
    return 'Demasiados intentos. Prueba de nuevo en unos minutos.';
  end if;
  if c.pin_hash = extensions.crypt(coalesce(pin, ''), c.pin_hash) then
    update public.claves set intentos = 0, bloqueado_hasta = null where persona_norm = c.persona_norm;
    return '';
  end if;
  update public.claves
    set intentos = case when intentos + 1 >= 5 then 0 else intentos + 1 end,
        bloqueado_hasta = case when intentos + 1 >= 5 then now() + interval '10 minutes' else bloqueado_hasta end
    where persona_norm = c.persona_norm;
  return 'Clave incorrecta.';
end;
$$;

create or replace function public.validar_regalo(t text, d text, pr numeric, l text)
returns text
language sql immutable
set search_path = public
as $$
  select case
    when length(trim(coalesce(t, ''))) = 0 then 'Falta el título.'
    when length(t) > 200 then 'El título es muy largo.'
    when length(coalesce(d, '')) > 500 then 'La descripción es muy larga.'
    when pr is not null and (pr < 0 or pr > 100000000) then 'El precio no es válido.'
    when coalesce(l, '') <> '' and (l !~* '^https?://' or length(l) > 1000) then 'El link debe empezar con http:// o https://'
    else ''
  end;
$$;

-- Lista propia (solo con clave correcta). Devuelve {"error": "..."} o {"regalos": [...]}
create or replace function public.mi_lista(quien text, pin text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  e text := public.check_pin(quien, pin);
begin
  if e <> '' then return jsonb_build_object('error', e); end if;
  return jsonb_build_object('regalos', coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', g.id, 'titulo', g.titulo, 'descripcion', g.descripcion, 'precio', g.precio, 'link', g.link
    ) order by g.created_at)
    from public.gifts g
    where public.norm(g.persona) = public.norm(quien) and not g.quitado
  ), '[]'::jsonb));
end;
$$;

create or replace function public.agregar_regalo(quien text, pin text, p_titulo text, p_descripcion text, p_precio numeric, p_link text)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  e text := public.check_pin(quien, pin);
  c public.claves%rowtype;
  nombre text;
begin
  if e <> '' then return e; end if;
  e := public.validar_regalo(p_titulo, p_descripcion, p_precio, p_link);
  if e <> '' then return e; end if;
  select * into c from public.claves where persona_norm = public.norm(quien);
  if (select count(*) from public.gifts g where public.norm(g.persona) = c.persona_norm and not g.quitado) >= 100 then
    return 'Llegaste al máximo de 100 regalos.';
  end if;
  -- usa el mismo nombre que ya tienen sus otros regalos, para que no se cree una lista aparte
  select g.persona into nombre from public.gifts g where public.norm(g.persona) = c.persona_norm order by g.created_at limit 1;
  insert into public.gifts (persona, titulo, descripcion, precio, link)
  values (coalesce(nombre, c.persona), trim(p_titulo), nullif(trim(coalesce(p_descripcion, '')), ''), p_precio, nullif(trim(coalesce(p_link, '')), ''));
  return '';
end;
$$;

create or replace function public.editar_regalo(quien text, pin text, gift uuid, p_titulo text, p_descripcion text, p_precio numeric, p_link text)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  e text := public.check_pin(quien, pin);
begin
  if e <> '' then return e; end if;
  e := public.validar_regalo(p_titulo, p_descripcion, p_precio, p_link);
  if e <> '' then return e; end if;
  update public.gifts g
    set titulo = trim(p_titulo),
        descripcion = nullif(trim(coalesce(p_descripcion, '')), ''),
        precio = p_precio,
        link = nullif(trim(coalesce(p_link, '')), '')
    where g.id = gift and public.norm(g.persona) = public.norm(quien) and not g.quitado;
  if not found then return 'No se encontró ese regalo.'; end if;
  return '';
end;
$$;

-- Si nadie lo ha comprado se borra; si ya lo compraron, queda oculto para el dueño pero visible para los demás
create or replace function public.quitar_regalo(quien text, pin text, gift uuid)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  e text := public.check_pin(quien, pin);
begin
  if e <> '' then return e; end if;
  if not exists (
    select 1 from public.gifts g
    where g.id = gift and public.norm(g.persona) = public.norm(quien) and not g.quitado
  ) then return 'No se encontró ese regalo.'; end if;
  if exists (select 1 from public.marks m where m.gift_id = gift) then
    update public.gifts set quitado = true where id = gift;
  else
    delete from public.gifts where id = gift;
  end if;
  return '';
end;
$$;

-- La vista general ahora incluye "quitado" y esconde los quitados que nadie compró
drop function if exists public.obtener(text);
create function public.obtener(quien text)
returns table (
  id uuid, persona text, titulo text, descripcion text,
  precio numeric, link text, propio boolean, comprado_por text, quitado boolean
)
language sql stable security definer
set search_path = public
as $$
  select g.id, g.persona, g.titulo, g.descripcion, g.precio, g.link,
         public.norm(g.persona) = public.norm(quien) as propio,
         case
           when public.norm(g.persona) = public.norm(quien) and not public.revelado() then null
           else m.buyer
         end as comprado_por,
         g.quitado
  from public.gifts g
  left join public.marks m on m.gift_id = g.id
  where not g.quitado
     or (m.gift_id is not null and public.norm(g.persona) <> public.norm(quien))
  order by g.created_at;
$$;

-- Aparecen en "¿Quién eres?" quienes tienen clave o regalos
create or replace function public.personas()
returns setof text
language sql stable security definer
set search_path = public
as $$
  select min(x.persona)
  from (
    select c.persona, c.created_at from public.claves c
    union all
    select g.persona, g.created_at from public.gifts g where not g.quitado
  ) x
  group by public.norm(x.persona)
  order by min(x.created_at);
$$;

-- Permisos: las funciones internas y poner_clave no se pueden llamar desde internet
revoke all on function public.poner_clave(text, text) from public, anon, authenticated;
revoke all on function public.check_pin(text, text) from public, anon, authenticated;
revoke all on function public.validar_regalo(text, text, numeric, text) from public, anon, authenticated;

revoke all on function public.mi_lista(text, text) from public;
revoke all on function public.agregar_regalo(text, text, text, text, numeric, text) from public;
revoke all on function public.editar_regalo(text, text, uuid, text, text, numeric, text) from public;
revoke all on function public.quitar_regalo(text, text, uuid) from public;
revoke all on function public.obtener(text) from public;
revoke all on function public.personas() from public;

grant execute on function public.mi_lista(text, text) to anon;
grant execute on function public.agregar_regalo(text, text, text, text, numeric, text) to anon;
grant execute on function public.editar_regalo(text, text, uuid, text, text, numeric, text) to anon;
grant execute on function public.quitar_regalo(text, text, uuid) to anon;
grant execute on function public.obtener(text) to anon;
grant execute on function public.personas() to anon;
