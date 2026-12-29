-- ==========================================================================
-- Paso 1 de 2 — correr ANTES de publicar la versión nueva de la tienda.
-- Agrega las funciones que registran pedidos y carritos. No quita nada: la
-- versión publicada sigue andando igual mientras tanto.
-- ==========================================================================

-- Intentos por conexión, para poder frenar a quien manda pedidos en serie.
-- No se guarda la IP sino un hash, y se borra a las 24 horas.
create table if not exists public.request_log (
  id     bigint generated always as identity primary key,
  kind   text not null,
  source text not null,
  at     timestamptz not null default now()
);
create index if not exists request_log_kind_at_idx on public.request_log (kind, at);
alter table public.request_log enable row level security;
revoke all on public.request_log from anon, authenticated;

-- Anota el intento y corta si se pasó del tope por conexión o del tope global.
create or replace function public.check_limit(
  p_kind text, p_per_source integer, p_total integer, p_window interval
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  headers json := nullif(current_setting('request.headers', true), '')::json;
  -- `cf-connecting-ip` lo pone Cloudflare y el visitante no lo puede cambiar;
  -- `x-forwarded-for` queda como respaldo.
  ip text := coalesce(headers ->> 'cf-connecting-ip', headers ->> 'x-forwarded-for', 'sin-ip');
  src text := encode(sha256(convert_to(ip || current_date::text, 'UTF8')), 'hex');
  mine integer;
  everyone integer;
begin
  -- De a uno por tipo: si no, mil pedidos simultáneos leerían todos "cero".
  perform pg_advisory_xact_lock(hashtext('check_limit:' || p_kind));
  delete from public.request_log where at < now() - interval '1 day';
  select count(*) filter (where source = src), count(*) into mine, everyone
    from public.request_log where kind = p_kind and at > now() - p_window;
  if mine >= p_per_source or everyone >= p_total then
    raise exception 'Demasiados pedidos seguidos. Esperá unos minutos.' using errcode = 'PT429';
  end if;
  insert into public.request_log (kind, source) values (p_kind, src);
end $$;
revoke all on function public.check_limit(text, integer, integer, interval) from public, anon, authenticated;

-- Registra un pedido. Del navegador sólo se aceptan los productos, las
-- cantidades, el cupón y los datos del comprador: precios, costo, descuento y
-- total salen de la base. Devuelve el total calculado.
create or replace function public.create_order(
  p_id text, p_items jsonb, p_coupon text, p_customer jsonb, p_payment_method text, p_address jsonb
) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_items jsonb;
  v_subtotal bigint;
  v_found integer;
  v_discount integer;
  v_coupon text := upper(nullif(trim(p_coupon), ''));
begin
  if p_id is null or p_id !~ '^AGN-[0-9A-Z]{4,12}$' then
    raise exception 'Número de pedido inválido' using errcode = '22023';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 60 then
    raise exception 'El pedido no tiene productos válidos' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) i
    where jsonb_typeof(i) <> 'object' or coalesce(i ->> 'slug', '') = '' or coalesce(i ->> 'qty', '') !~ '^[1-9][0-9]{0,2}$'
  ) or (select count(*) <> count(distinct i ->> 'slug') from jsonb_array_elements(p_items) i) then
    raise exception 'El pedido no tiene productos válidos' using errcode = '22023';
  end if;
  if coalesce(length(trim(p_customer ->> 'name')), 0) not between 1 and 120
     or coalesce(length(trim(p_customer ->> 'email')), 0) not between 3 and 200
     or coalesce(length(trim(p_customer ->> 'whatsapp')), 0) not between 6 and 40
     or length(coalesce(p_payment_method, '')) > 40
     or exists (select 1 from unnest(array['province', 'city', 'street', 'zip']) k
                where coalesce(length(trim(p_address ->> k)), 0) not between 1 and 200) then
    raise exception 'Faltan datos o son demasiado largos' using errcode = '22023';
  end if;

  perform public.check_limit('order', 5, 60, interval '10 minutes');

  select jsonb_agg(jsonb_build_object(
           'slug', p.slug, 'name', p.name, 'price', p.price, 'cost', p.cost,
           'qty', (i ->> 'qty')::integer, 'category', p.category)),
         sum(p.price::bigint * (i ->> 'qty')::integer), count(*)
    into v_items, v_subtotal, v_found
    from jsonb_array_elements(p_items) i
    join public.products p on p.slug = i ->> 'slug';
  if v_found <> jsonb_array_length(p_items) then
    raise exception 'Hay un producto que ya no está en el catálogo' using errcode = '22023';
  end if;

  -- Los cupones se repiten en src/context/CartContext.tsx, que sólo los muestra.
  if v_coupon is distinct from 'GUANTIN10' then v_coupon := null; end if;
  v_discount := case when v_coupon = 'GUANTIN10' then round(v_subtotal * 0.1) else 0 end;

  insert into public.orders (id, items, subtotal, discount, shipping, total, coupon, customer, payment_method, address)
  values (
    p_id, v_items, v_subtotal, v_discount, 0, v_subtotal - v_discount, v_coupon,
    jsonb_build_object('name', trim(p_customer ->> 'name'), 'email', trim(p_customer ->> 'email'),
                       'whatsapp', trim(p_customer ->> 'whatsapp')),
    p_payment_method,
    jsonb_build_object('province', trim(p_address ->> 'province'), 'city', trim(p_address ->> 'city'),
                       'street', trim(p_address ->> 'street'), 'zip', trim(p_address ->> 'zip'))
  );
  return v_subtotal - v_discount;
end $$;
revoke all on function public.create_order(text, jsonb, text, jsonb, text, jsonb) from public;
grant execute on function public.create_order(text, jsonb, text, jsonb, text, jsonb) to anon, authenticated;

-- Registra o actualiza un carrito anónimo, con el mismo criterio: los nombres
-- y precios salen de la base. `p_converted` lo cierra cuando terminó en compra.
create or replace function public.track_cart(p_id uuid, p_items jsonb, p_converted boolean default false)
returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_converted then
    update public.carts set converted_at = now(), updated_at = now()
     where id = p_id::text and converted_at is null;
    return;
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 60
     or exists (select 1 from jsonb_array_elements(p_items) i
                where jsonb_typeof(i) <> 'object' or coalesce(i ->> 'qty', '') !~ '^[1-9][0-9]{0,2}$') then
    raise exception 'Carrito inválido' using errcode = '22023';
  end if;
  perform public.check_limit('cart', 60, 2000, interval '10 minutes');
  insert into public.carts as c (id, updated_at, items, subtotal)
  select p_id::text, now(),
         jsonb_agg(jsonb_build_object('slug', p.slug, 'name', p.name, 'qty', (i ->> 'qty')::integer)),
         sum(p.price * (i ->> 'qty')::integer)
    from jsonb_array_elements(p_items) i
    join public.products p on p.slug = i ->> 'slug'
  having count(*) > 0
  on conflict (id) do update
     set updated_at = excluded.updated_at, items = excluded.items, subtotal = excluded.subtotal
   where c.converted_at is null;
end $$;
revoke all on function public.track_cart(uuid, jsonb, boolean) from public;
grant execute on function public.track_cart(uuid, jsonb, boolean) to anon, authenticated;

notify pgrst, 'reload schema';
