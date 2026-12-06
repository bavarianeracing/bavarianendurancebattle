begin;

create table public.beb_merch_products (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) > 0),
  category text not null check (category in ('parts', 'apparel')),
  variant text not null,
  supplier text not null,
  sku text not null,
  supplier_cost bigint not null check (supplier_cost between 0 and 100000000),
  price bigint not null check (price between 1 and 1000000),
  active boolean not null default false,
  unique (supplier, sku)
);

-- An address-specific quote records the tax and shipping BEB reviewed.
-- Teams accept the saved total; browsers never supply prices or tax amounts.
create table public.beb_merch_quotes as
select team_id from public.beb_merch_accounts with no data;
alter table public.beb_merch_quotes
  alter column team_id set not null,
  add foreign key (team_id) references public.beb_merch_accounts,
  add column id uuid primary key default gen_random_uuid(),
  add column product_id uuid not null references public.beb_merch_products,
  add column quantity integer not null check (quantity between 1 and 100),
  add column ship_to text not null check (length(trim(ship_to)) between 10 and 500),
  add column subtotal bigint,
  add column tax bigint check (tax between 0 and 100000000),
  add column shipping bigint check (shipping between 0 and 100000000),
  add column voucher jsonb,
  add column expires_at timestamptz,
  add column created_at timestamptz not null default now();

alter table public.beb_merch_products enable row level security;
alter table public.beb_merch_quotes enable row level security;
revoke all on public.beb_merch_products, public.beb_merch_quotes from public, anon, authenticated, service_role;
grant select, insert, update on public.beb_merch_products to service_role;
grant select on public.beb_merch_quotes to service_role;

create function public.beb_merch_catalog()
returns table(id uuid, name text, category text, variant text, price bigint)
language sql stable security definer set search_path = pg_catalog as $$
  select p.id, p.name, p.category, p.variant, p.price
  from public.beb_merch_products p
  where p.active and exists (
    select 1 from public.teams t join public.beb_merch_accounts a on a.team_id = t.id
    where t.owner_id = auth.uid() and a.entry_confirmed
  )
  order by p.category, p.name, p.variant;
$$;

create function public.beb_merch_request_quote(
  p_team public.beb_merch_accounts.team_id%type, p_product uuid,
  p_quantity integer, p_ship_to text
) returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare quote_id uuid;
begin
  if not exists (
    select 1 from public.teams t join public.beb_merch_accounts a on a.team_id = t.id
    where t.id = p_team and t.owner_id = auth.uid() and a.entry_confirmed
  ) then raise exception 'Confirmed team owner required'; end if;

  if not exists (select 1 from public.beb_merch_products where id = p_product and active)
  then raise exception 'Product unavailable'; end if;

  insert into public.beb_merch_quotes(team_id, product_id, quantity, ship_to)
  values (p_team, p_product, p_quantity, trim(p_ship_to)) returning id into quote_id;
  return quote_id;
end;
$$;

create function public.beb_merch_price_quote(p_quote uuid, p_tax bigint, p_shipping bigint)
returns void language plpgsql security definer set search_path = pg_catalog as $$
declare q public.beb_merch_quotes%rowtype;
declare p public.beb_merch_products%rowtype;
begin
  if p_tax is null or p_shipping is null then raise exception 'Tax and shipping required'; end if;
  select * into strict q from public.beb_merch_quotes where id = p_quote for update;
  if q.expires_at is not null then raise exception 'Quote already issued'; end if;

  select * into strict p from public.beb_merch_products where id = q.product_id and active;
  update public.beb_merch_quotes set
    subtotal = p.price * q.quantity, tax = p_tax, shipping = p_shipping,
    expires_at = now() + interval '48 hours',
    voucher = jsonb_build_object(
      'product', p.name, 'variant', p.variant, 'supplier', p.supplier,
      'sku', p.sku, 'quantity', q.quantity, 'ship_to', q.ship_to,
      'supplier_cost', p.supplier_cost * q.quantity
    )
  where id = p_quote;
end;
$$;

create function public.beb_merch_accept_quote(p_quote uuid)
returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare q public.beb_merch_quotes%rowtype;
begin
  select * into strict q from public.beb_merch_quotes where id = p_quote for update;
  if not exists (select 1 from public.teams where id = q.team_id and owner_id = auth.uid())
  then raise exception 'Team owner required'; end if;

  if exists (select 1 from public.beb_merch_orders where order_id = q.id) then return q.id; end if;
  if q.expires_at is null or q.expires_at <= clock_timestamp()
  then raise exception 'An active quote is required'; end if;

  perform public.beb_merch_reserve(q.team_id, q.id, q.subtotal, q.tax, q.shipping, q.voucher);
  return q.id;
end;
$$;

create function public.beb_merch_team_store(p_team public.beb_merch_accounts.team_id%type)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select jsonb_build_object(
    'entry_confirmed', b.entry_confirmed, 'available', greatest(b.balance, 0),
    'reserved', b.reserved, 'spent', b.spent, 'needs_review', b.balance < 0,
    'quotes', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', q.id, 'product', coalesce(q.voucher->>'product', p.name),
        'variant', coalesce(q.voucher->>'variant', p.variant),
        'quantity', q.quantity, 'subtotal', q.subtotal, 'tax', q.tax, 'shipping', q.shipping,
        'expires_at', q.expires_at, 'status', coalesce(o.status,
          case when q.expires_at is null then 'requested'
            when q.expires_at <= now() then 'expired' else 'quoted' end)
      ) order by q.created_at desc)
      from public.beb_merch_quotes q
      join public.beb_merch_products p on p.id = q.product_id
      left join public.beb_merch_orders o on o.order_id = q.id
      where q.team_id = t.id
    ), '[]'::jsonb)
  )
  from public.teams t join public.beb_merch_balances b on b.team_id = t.id
  where t.id = p_team and t.owner_id = auth.uid();
$$;

revoke execute on function public.beb_merch_catalog(),
  public.beb_merch_request_quote(public.beb_merch_accounts.team_id%type, uuid, integer, text),
  public.beb_merch_accept_quote(uuid),
  public.beb_merch_team_store(public.beb_merch_accounts.team_id%type),
  public.beb_merch_price_quote(uuid, bigint, bigint)
  from public, anon, authenticated;
grant execute on function public.beb_merch_catalog(),
  public.beb_merch_request_quote(public.beb_merch_accounts.team_id%type, uuid, integer, text),
  public.beb_merch_accept_quote(uuid),
  public.beb_merch_team_store(public.beb_merch_accounts.team_id%type) to authenticated;
grant execute on function public.beb_merch_price_quote(uuid, bigint, bigint) to service_role;

commit;
