begin;

create function public.beb_merch_staff_catalog()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  return coalesce((
    select jsonb_agg(to_jsonb(p) order by p.category, p.name, p.variant, p.id)
    from public.beb_merch_products p
  ), '[]'::jsonb);
end;
$$;

create function public.beb_merch_staff_add_product(
  p_name text, p_category text, p_variant text, p_supplier text, p_sku text,
  p_supplier_cost bigint, p_price bigint
) returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare product_id uuid;
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  if coalesce(length(btrim(p_name)), 0) not between 1 and 160
    or coalesce(length(btrim(p_variant)), 0) not between 1 and 120
    or coalesce(length(btrim(p_supplier)), 0) not between 1 and 160
    or coalesce(length(btrim(p_sku)), 0) not between 1 and 120
  then raise exception 'Product name, option, supplier, and SKU are required'; end if;

  insert into public.beb_merch_products(name, category, variant, supplier, sku, supplier_cost, price, active)
  values (btrim(p_name), p_category, btrim(p_variant), btrim(p_supplier), btrim(p_sku), p_supplier_cost, p_price, false)
  returning id into product_id;
  return product_id;
end;
$$;

create function public.beb_merch_staff_set_product_active(p_product uuid, p_active boolean)
returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;
  if p_active is null then raise exception 'Product status is required'; end if;

  update public.beb_merch_products set active = p_active where id = p_product;
  if not found then raise exception 'Product not found'; end if;
end;
$$;

revoke execute on function public.beb_merch_staff_catalog(),
  public.beb_merch_staff_add_product(text, text, text, text, text, bigint, bigint),
  public.beb_merch_staff_set_product_active(uuid, boolean) from public, anon, authenticated;
grant execute on function public.beb_merch_staff_catalog(),
  public.beb_merch_staff_add_product(text, text, text, text, text, bigint, bigint),
  public.beb_merch_staff_set_product_active(uuid, boolean) to authenticated;

commit;
