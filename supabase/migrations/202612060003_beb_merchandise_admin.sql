begin;

create function public.beb_merch_staff_queue()
returns jsonb language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', q.id, 'team_id', q.team_id, 'ship_to', q.ship_to,
      'product', coalesce(q.voucher->>'product', p.name),
      'variant', coalesce(q.voucher->>'variant', p.variant),
      'supplier', coalesce(q.voucher->>'supplier', p.supplier),
      'sku', coalesce(q.voucher->>'sku', p.sku), 'quantity', q.quantity,
      'supplier_cost', coalesce((q.voucher->>'supplier_cost')::bigint, p.supplier_cost * q.quantity),
      'subtotal', coalesce(q.subtotal, p.price * q.quantity), 'tax', q.tax,
      'shipping', q.shipping, 'status', coalesce(o.status,
        case when q.expires_at is null then 'requested'
          when q.expires_at <= now() then 'expired' else 'quoted' end)
    ) order by q.created_at desc)
    from public.beb_merch_quotes q join public.beb_merch_products p on p.id = q.product_id
    left join public.beb_merch_orders o on o.order_id = q.id
  ), '[]'::jsonb);
end;
$$;

create function public.beb_merch_staff_quote(p_quote uuid, p_tax bigint, p_shipping bigint, p_expected_subtotal bigint)
returns void language plpgsql security definer set search_path = pg_catalog as $$
declare current_subtotal bigint;
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  select p.price * q.quantity into strict current_subtotal
  from public.beb_merch_quotes q join public.beb_merch_products p on p.id = q.product_id
  where q.id = p_quote
  for update of q for share of p;
  if current_subtotal is distinct from p_expected_subtotal
  then raise exception 'Catalog price changed. Refresh the queue and recalculate tax.'; end if;

  perform public.beb_merch_price_quote(p_quote, p_tax, p_shipping);
end;
$$;

create function public.beb_merch_staff_close(p_order uuid, p_status text)
returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  perform public.beb_merch_close_order(p_order, p_status);
end;
$$;

revoke execute on function public.beb_merch_staff_queue(),
  public.beb_merch_staff_quote(uuid, bigint, bigint, bigint),
  public.beb_merch_staff_close(uuid, text) from public, anon, authenticated;
grant execute on function public.beb_merch_staff_queue(),
  public.beb_merch_staff_quote(uuid, bigint, bigint, bigint),
  public.beb_merch_staff_close(uuid, text) to authenticated;

commit;
