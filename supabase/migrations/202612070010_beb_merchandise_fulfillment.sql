begin;

create table public.beb_merch_fulfillment (
  order_id uuid primary key references public.beb_merch_orders,
  supplier_invoice text not null check (length(btrim(supplier_invoice)) between 1 and 120),
  carrier text not null check (length(btrim(carrier)) between 1 and 80),
  tracking text not null check (length(btrim(tracking)) between 1 and 120),
  recorded_by uuid not null,
  recorded_at timestamptz not null default clock_timestamp()
);

alter table public.beb_merch_fulfillment enable row level security;
revoke all on public.beb_merch_fulfillment from public, anon, authenticated, service_role;
grant select on public.beb_merch_fulfillment to service_role;

create function public.beb_merch_staff_fulfill(
  p_order uuid, p_invoice text, p_carrier text, p_tracking text
) returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  perform public.beb_merch_close_order(p_order, 'fulfilled');

  insert into public.beb_merch_fulfillment(order_id, supplier_invoice, carrier, tracking, recorded_by)
  values (p_order, btrim(p_invoice), btrim(p_carrier), btrim(p_tracking), auth.uid())
  on conflict (order_id) do nothing;

  if not exists (
    select 1 from public.beb_merch_fulfillment where order_id = p_order
    and (supplier_invoice, carrier, tracking) = (btrim(p_invoice), btrim(p_carrier), btrim(p_tracking))
  ) then raise exception 'Fulfillment details already recorded for this order'; end if;
end;
$$;

create or replace function public.beb_merch_staff_close(p_order uuid, p_status text)
returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;
  if p_status is distinct from 'cancelled'
  then raise exception 'Use the fulfillment form to record supplier and tracking details'; end if;
  perform public.beb_merch_close_order(p_order, p_status);
end;
$$;

create function public.beb_merch_shipping(p_orders uuid[])
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  with viewer as (
    select auth.uid() as user_id, public.is_beb_admin() is true as staff
  )
  select coalesce(jsonb_object_agg(f.order_id, jsonb_strip_nulls(jsonb_build_object(
    'carrier', f.carrier, 'tracking', f.tracking,
    'supplier_invoice', case when v.staff then f.supplier_invoice end
  ))), '{}'::jsonb)
  from public.beb_merch_fulfillment f
  join public.beb_merch_orders o using (order_id)
  join public.teams t on t.id = o.team_id
  cross join viewer v
  where f.order_id = any(p_orders) and v.user_id is not null
    and (v.staff or t.owner_id = v.user_id);
$$;

revoke execute on function public.beb_merch_staff_fulfill(uuid, text, text, text),
  public.beb_merch_shipping(uuid[]) from public, anon, authenticated;
grant execute on function public.beb_merch_staff_fulfill(uuid, text, text, text),
  public.beb_merch_shipping(uuid[]) to authenticated;

commit;
