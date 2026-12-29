-- ==========================================================================
-- Paso 2 de 2 — correr DESPUÉS de publicar la versión nueva de la tienda.
-- Si se corre antes, la versión vieja deja de registrar pedidos y de mostrar
-- el catálogo.
-- ==========================================================================

-- Pedidos y carritos sólo entran por create_order y track_cart.
drop policy if exists "orders_insert_public" on public.orders;
drop policy if exists "carts_write_public"   on public.carts;
drop policy if exists "carts_update_public"  on public.carts;

-- El costo de compra es un dato del negocio: el público ve el resto de las
-- columnas. El panel entra con sesión y lo sigue viendo.
revoke select on public.products from anon;
grant select (slug, name, brand, price, compare_at, category, art, rating, reviews, badge,
              featured, description, specs, stock, colors, image_urls) on public.products to anon;

notify pgrst, 'reload schema';
