-- =====================================================================
-- Chimenea — base de datos para Supabase
-- Pégalo completo en: Supabase > SQL Editor > New query > Run
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tablas (nadie puede leerlas directamente) ----------
create table if not exists public.fireplaces (
  id          text primary key check (id ~ '^[a-z0-9-]{3,40}$'),
  owner_name  text not null check (char_length(owner_name) between 1 and 60),
  theme       text not null default 'warm-editorial'
              check (theme in ('warm-editorial','nordic-sage','petrol-cream','burgundy-sand','midnight-gold')),
  code_hash   text not null unique,          -- solo se guarda el hash del código
  created_at  timestamptz not null default now()
);

create table if not exists public.stockings (
  id            uuid primary key default gen_random_uuid(),
  fireplace_id  text not null references public.fireplaces(id) on delete cascade,
  sender_name   text not null check (char_length(sender_name) between 1 and 60),
  category      text not null check (category in ('message','advice','recommendation')),
  color         text not null check (color ~ '^#[0-9a-fA-F]{6}$'),
  content       text not null check (char_length(content) between 1 and 1000),
  style         text not null default 'classic',
  edit_hash     text,                         -- hash del token que permite al visitante borrar SU bota
  created_at    timestamptz not null default now()
);

-- Para bases ya creadas con una versión anterior de este script:
alter table public.stockings add column if not exists style text not null default 'classic';
alter table public.stockings add column if not exists edit_hash text;
alter table public.stockings drop constraint if exists stockings_style_check;
alter table public.stockings add constraint stockings_style_check
  check (style in ('classic','stripes','dots','snow','hearts','stars','plaid'));

create index if not exists stockings_fireplace_idx on public.stockings (fireplace_id, created_at);

-- Seguridad: con RLS activo y sin políticas, la clave pública no puede leer ni escribir las tablas.
-- Todo el acceso pasa por las funciones de abajo.
alter table public.fireplaces enable row level security;
alter table public.stockings  enable row level security;
revoke all on public.fireplaces from anon, authenticated;
revoke all on public.stockings  from anon, authenticated;

-- ---------- Fecha en que se abren las botas (medianoche del 25, hora de República Dominicana) ----------
create or replace function public.unlock_at() returns timestamptz
language sql immutable as $$ select timestamptz '2026-12-25 00:00:00-04' $$;

create or replace function public.hash_code(p_code text) returns text
language sql immutable security definer set search_path = public, extensions as $$
  select encode(extensions.digest(upper(btrim(p_code)), 'sha256'), 'hex')
$$;

-- ---------- Crear chimenea ----------
create or replace function public.create_fireplace(p_id text, p_owner text, p_theme text, p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare r public.fireplaces;
begin
  if p_code is null or char_length(btrim(p_code)) < 8 then
    raise exception 'invalid code';
  end if;
  insert into public.fireplaces (id, owner_name, theme, code_hash)
  values (p_id, btrim(p_owner), coalesce(p_theme, 'warm-editorial'), public.hash_code(p_code))
  returning * into r;
  return json_build_object('id', r.id, 'owner_name', r.owner_name, 'theme', r.theme,
                           'created_at', r.created_at, 'stockings', '[]'::json);
end $$;

-- ---------- Vista pública: sin nombres ni contenido ----------
create or replace function public.get_fireplace(p_id text)
returns json language sql security definer set search_path = public as $$
  select json_build_object(
    'id', f.id, 'owner_name', f.owner_name, 'theme', f.theme, 'created_at', f.created_at,
    'stockings', coalesce((
      select json_agg(json_build_object('id', s.id, 'category', s.category,
                                        'color', s.color, 'style', s.style, 'created_at', s.created_at)
                      order by s.created_at)
      from public.stockings s where s.fireplace_id = f.id), '[]'::json))
  from public.fireplaces f where f.id = p_id
$$;

-- ---------- Colgar una bota (cualquiera con el link) ----------
drop function if exists public.hang_stocking(text, text, text, text, text);

create or replace function public.hang_stocking(
  p_fp text, p_sender text, p_category text, p_color text, p_content text, p_style text, p_token text)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare new_id uuid;
begin
  if not exists (select 1 from public.fireplaces where id = p_fp) then
    raise exception 'fireplace not found';
  end if;
  if (select count(*) from public.stockings where fireplace_id = p_fp) >= 300 then
    raise exception 'fireplace full';
  end if;
  insert into public.stockings (fireplace_id, sender_name, category, color, content, style, edit_hash)
  values (p_fp, btrim(p_sender), p_category, p_color, btrim(p_content),
          coalesce(nullif(p_style, ''), 'classic'),
          case when p_token is null or p_token = '' then null else public.hash_code(p_token) end)
  returning id into new_id;
  return new_id;
end $$;

-- ---------- Vista del propietario: nombres siempre; contenido solo desde el 25 ----------
create or replace function public.owner_view(p_id text, p_code text)
returns json language sql security definer set search_path = public, extensions as $$
  select json_build_object(
    'id', f.id, 'owner_name', f.owner_name, 'theme', f.theme, 'created_at', f.created_at,
    'stockings', coalesce((
      select json_agg(json_build_object(
               'id', s.id, 'category', s.category, 'color', s.color, 'style', s.style, 'created_at', s.created_at,
               'sender_name', s.sender_name,
               'content', case when now() >= public.unlock_at() then s.content else null end)
             order by s.created_at)
      from public.stockings s where s.fireplace_id = f.id), '[]'::json))
  from public.fireplaces f
  where f.id = p_id and f.code_hash = public.hash_code(p_code)
$$;

-- ---------- Entrar con el código desde cualquier teléfono ----------
create or replace function public.login_with_code(p_code text)
returns text language sql security definer set search_path = public, extensions as $$
  select f.id from public.fireplaces f where f.code_hash = public.hash_code(p_code)
$$;

-- ---------- Cambiar colores (solo propietario) ----------
create or replace function public.set_theme(p_id text, p_code text, p_theme text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  update public.fireplaces set theme = p_theme
  where id = p_id and code_hash = public.hash_code(p_code);
end $$;

-- ---------- Borrar una bota ----------
-- El propietario puede borrar cualquiera; un visitante solo la que él mismo colgó (con su token).
create or replace function public.delete_stocking_owner(p_fp text, p_code text, p_id uuid)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  if not exists (select 1 from public.fireplaces where id = p_fp and code_hash = public.hash_code(p_code)) then
    return false;
  end if;
  delete from public.stockings where id = p_id and fireplace_id = p_fp;
  get diagnostics n = row_count;
  return n > 0;
end $$;

create or replace function public.delete_stocking_mine(p_fp text, p_id uuid, p_token text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  if p_token is null or p_token = '' then return false; end if;
  delete from public.stockings
  where id = p_id and fireplace_id = p_fp and edit_hash is not null and edit_hash = public.hash_code(p_token);
  get diagnostics n = row_count;
  return n > 0;
end $$;

-- ---------- Permisos: solo estas funciones son públicas ----------
revoke all on function public.hash_code(text) from public, anon, authenticated;
grant execute on function public.create_fireplace(text, text, text, text) to anon, authenticated;
grant execute on function public.get_fireplace(text)                      to anon, authenticated;
grant execute on function public.hang_stocking(text, text, text, text, text, text, text) to anon, authenticated;
grant execute on function public.delete_stocking_owner(text, text, uuid) to anon, authenticated;
grant execute on function public.delete_stocking_mine(text, uuid, text) to anon, authenticated;
grant execute on function public.owner_view(text, text)                   to anon, authenticated;
grant execute on function public.login_with_code(text)                    to anon, authenticated;
grant execute on function public.set_theme(text, text, text)              to anon, authenticated;
