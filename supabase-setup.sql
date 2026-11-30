-- Bingo Familiar · Nochebuena 2026
-- Ya aplicado en el proyecto Supabase "bingo" (migración bingo_setup).
-- El PIN real no está en este archivo: se guarda solo en la base.

create table if not exists public.cartones (
  id            int primary key check (id between 1 and 36),
  nombre        text,
  token         uuid,
  registrado_at timestamptz,
  firma         text,
  firmado_at    timestamptz,
  marks         jsonb not null default '[]'::jsonb,
  lineas        int not null default 0,
  lleno         boolean not null default false,
  updated_at    timestamptz not null default now()
);

insert into public.cartones (id)
select g from generate_series(1, 36) g
on conflict (id) do nothing;

create table if not exists public.config (k text primary key, v text not null);
insert into public.config (k, v) values ('admin_pin', '2412')   -- <<< CAMBIÁ ESTE PIN
on conflict (k) do update set v = excluded.v;

-- Nadie toca las tablas directo: todo pasa por las funciones de abajo.
alter table public.cartones enable row level security;
alter table public.config   enable row level security;
revoke all on public.cartones from anon, authenticated;
revoke all on public.config   from anon, authenticated;

-- Registrar (o volver a entrar a) un cartón.
-- Vale si está libre, si es el mismo celular, o si el nombre coincide con el asignado.
create or replace function public.registrar(p_id int, p_nombre text, p_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare r public.cartones; otro public.cartones;
begin
  if coalesce(trim(p_nombre), '') = '' then
    return json_build_object('ok', false, 'error', 'sin_nombre');
  end if;
  -- un cartón por celular (el admin lo libera desde el panel)
  select * into otro from public.cartones where token = p_token and id <> p_id limit 1;
  if found then
    return json_build_object('ok', false, 'error', 'otro_carton', 'id', otro.id, 'nombre', otro.nombre);
  end if;
  select * into r from public.cartones where id = p_id for update;
  if not found then
    return json_build_object('ok', false, 'error', 'no_existe');
  end if;
  if r.nombre is null
     or r.token = p_token
     or lower(trim(r.nombre)) = lower(trim(p_nombre)) then
    update public.cartones
       set nombre = coalesce(r.nombre, trim(p_nombre)),
           token = p_token,
           registrado_at = coalesce(r.registrado_at, now()),
           updated_at = now()
     where id = p_id
     returning * into r;
    return json_build_object('ok', true, 'nombre', r.nombre,
                             'firmado', r.firma is not null, 'marks', r.marks);
  end if;
  return json_build_object('ok', false, 'error', 'tomado', 'nombre', r.nombre);
end $$;

create or replace function public.firmar(p_id int, p_token uuid, p_firma text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update public.cartones set firma = p_firma, firmado_at = now(), updated_at = now()
   where id = p_id and token = p_token;
  return found;
end $$;

create or replace function public.guardar_sellos(p_id int, p_token uuid, p_marks jsonb, p_lineas int, p_lleno boolean)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update public.cartones set marks = p_marks, lineas = p_lineas, lleno = p_lleno, updated_at = now()
   where id = p_id and token = p_token;
  return found;
end $$;

-- Lo que puede ver cualquiera: quién tiene cada cartón y cómo va (sin firmas ni tokens).
create or replace function public.estado()
returns table (id int, nombre text, registrado boolean, firmado boolean, marks jsonb,
               lineas int, lleno boolean, updated_at timestamptz)
language sql security definer set search_path = public as $$
  select c.id, c.nombre, c.registrado_at is not null, c.firma is not null, c.marks,
         c.lineas, c.lleno, c.updated_at
    from public.cartones c order by c.id;
$$;

-- Administrador (con PIN): asignar un nombre a un cartón, o liberarlo.
create or replace function public.admin_asignar(p_pin text, p_id int, p_nombre text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if p_pin is distinct from (select v from public.config where k = 'admin_pin') then return false; end if;
  update public.cartones
     set nombre = nullif(trim(p_nombre), ''), token = null, registrado_at = null,
         firma = null, firmado_at = null, marks = '[]'::jsonb, lineas = 0, lleno = false,
         updated_at = now()
   where id = p_id;
  return found;
end $$;

create or replace function public.admin_check(p_pin text)
returns boolean language sql security definer set search_path = public as $$
  select p_pin = (select v from public.config where k = 'admin_pin');
$$;

grant execute on function public.registrar(int, text, uuid)                     to anon, authenticated;
grant execute on function public.firmar(int, uuid, text)                        to anon, authenticated;
grant execute on function public.guardar_sellos(int, uuid, jsonb, int, boolean) to anon, authenticated;
grant execute on function public.estado()                                       to anon, authenticated;
grant execute on function public.admin_asignar(text, int, text)                 to anon, authenticated;
grant execute on function public.admin_check(text)                              to anon, authenticated;

-- ============================================================================
-- Migración lineas_en_servidor_y_podio (29/11/2026, ya aplicada)
-- La base calcula líneas y bingo desde los sellos (no le cree al celular) y guarda
-- la hora de la primera línea y del bingo de cada cartón, para el podio.
alter table public.cartones
  add column if not exists linea_at timestamptz,
  add column if not exists bingo_at timestamptz;

create or replace function public.cartones_calcular()
returns trigger language plpgsql set search_path = public as $$
declare n int := 0; todo boolean := false;
begin
  if jsonb_typeof(new.marks) = 'array' and jsonb_array_length(new.marks) = 16 then
    select count(*) into n
      from (values (array[0,1,2,3]),(array[4,5,6,7]),(array[8,9,10,11]),(array[12,13,14,15]),
                   (array[0,4,8,12]),(array[1,5,9,13]),(array[2,6,10,14]),(array[3,7,11,15]),
                   (array[0,5,10,15]),(array[3,6,9,12])) as l(ix)
     where (select bool_and((new.marks -> i) = 'true'::jsonb) from unnest(l.ix) as i);
    select coalesce(bool_and(v = 'true'::jsonb), false) into todo from jsonb_array_elements(new.marks) as v;
  end if;
  new.lineas   := n;
  new.lleno    := todo;
  new.linea_at := case when n > 0 then coalesce(old.linea_at, now()) end;
  new.bingo_at := case when todo  then coalesce(old.bingo_at, now()) end;
  return new;
end $$;

drop trigger if exists cartones_calcular on public.cartones;
create trigger cartones_calcular before update on public.cartones
  for each row execute function public.cartones_calcular();

create or replace function public.podio()
returns table (tipo text, id int, nombre text, at timestamptz)
language sql security definer set search_path = public as $$
  (select 'linea'::text, c.id, c.nombre, c.linea_at from public.cartones c
    where c.linea_at is not null order by c.linea_at limit 3)
  union all
  (select 'bingo'::text, c.id, c.nombre, c.bingo_at from public.cartones c
    where c.bingo_at is not null order by c.bingo_at limit 3);
$$;
grant execute on function public.podio() to anon, authenticated;

-- ============================================================================
-- Migraciones reiniciar_e_invitados e invitados_apodos (29/11/2026, ya aplicadas)
-- config.partida: id de la partida; los celulares lo comparan y olvidan una partida vieja.
-- config.invitados: lista JSON de nombres completos, con apodos opcionales entre paréntesis:
--   ["Gabriela Pérez (Gaby, Gabi)", "Andrés Pérez (Andy)"]
-- partida()                      -> id de la partida actual (público)
-- admin_reiniciar(pin)           -> libera los 36 cartones y abre una partida nueva
-- admin_invitados(pin [, lista]) -> lee o reemplaza la lista de invitados
-- invitados_sugerir(texto)       -> hasta 5 nombres cuyo nombre o apodo empieza con cada palabra escrita
-- (definiciones completas: ver el historial de migraciones del proyecto en Supabase)
