-- BEB Staging setup for project shcqvvqeptwwdosfvfyi.
-- Run this script once in a new, empty staging project.
-- This test schema supports merchandise, funding and public profile review.
begin;

do $$
begin
  if to_regclass('public.teams') is not null or to_regclass('public.beb_merch_accounts') is not null then
    raise exception 'BEB staging setup requires an empty database. No changes were applied.';
  end if;
end;
$$;

create table public.teams (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid references auth.users(id),
  team_name text not null,
  slug text not null unique,
  status text not null default 'draft',
  hometown text,
  car_year integer,
  car_model text,
  racing_class text,
  race_number text,
  team_story text,
  logo_url text,
  car_photo_url text,
  car_chassis text,
  car_engine text
);

create table public.team_drivers (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id),
  driver_name text not null,
  hometown text
);

create table public.beb_admins (
  user_id uuid primary key references auth.users(id)
);

alter table public.teams enable row level security;
alter table public.team_drivers enable row level security;
alter table public.beb_admins enable row level security;
revoke all on public.teams, public.team_drivers, public.beb_admins from public, anon, authenticated;
grant select on public.teams, public.team_drivers to anon, authenticated;

create policy staging_published_teams on public.teams
  for select to anon, authenticated using (status = 'published');
create policy staging_team_owner on public.teams
  for select to authenticated using (owner_id = (select auth.uid()));
create policy staging_published_drivers on public.team_drivers
  for select to anon, authenticated using (
    exists (select 1 from public.teams t where t.id = team_id and t.status = 'published')
  );

create function public.is_beb_admin()
returns boolean language sql stable security definer set search_path = pg_catalog as $$
  select exists (select 1 from public.beb_admins where user_id = auth.uid());
$$;
revoke execute on function public.is_beb_admin() from public, anon, authenticated;
grant execute on function public.is_beb_admin() to authenticated;

-- 202612060001_beb_merchandise_ledger.sql
-- Inaugural BEB merchandise program. All monetary values are USD cents.
-- Inherit the existing team identifier type before adding the foreign key.
create table public.beb_merch_accounts as
select id as team_id from public.teams with no data;
alter table public.beb_merch_accounts
  add primary key (team_id),
  add foreign key (team_id) references public.teams(id) on delete restrict,
  add column entry_confirmed boolean not null default false;

create table public.beb_merch_payments (
  payment_ref text primary key check (length(payment_ref) between 1 and 255),
  team_id text not null,
  amount bigint not null check (amount between 1 and 100000000),
  posted_at timestamptz not null default now()
);

create table public.beb_merch_reversals (
  reversal_ref text primary key check (length(reversal_ref) between 1 and 255),
  payment_ref text not null references public.beb_merch_payments,
  amount bigint not null check (amount between 1 and 100000000),
  posted_at timestamptz not null default now()
);

create table public.beb_merch_orders (
  order_id uuid primary key,
  team_id text not null,
  subtotal bigint not null check (subtotal between 1 and 100000000),
  tax bigint not null check (tax between 0 and 100000000),
  shipping bigint not null check (shipping between 0 and 100000000),
  total bigint generated always as (subtotal + tax + shipping) stored,
  voucher jsonb not null check (jsonb_typeof(voucher) = 'object'),
  status text not null default 'reserved' check (status in ('reserved','fulfilled','cancelled')),
  created_at timestamptz not null default now(),
  closed_at timestamptz
);

create index on public.beb_merch_payments(team_id);
create index on public.beb_merch_orders(team_id);
create index on public.beb_merch_reversals(payment_ref);

-- Use the account's identifier type on all team references.
do $$
declare team_type text;
begin
  select format_type(atttypid, atttypmod) into strict team_type
  from pg_attribute
  where attrelid = 'public.beb_merch_accounts'::regclass and attname = 'team_id';

  execute format('alter table public.beb_merch_payments alter column team_id type %s using team_id::%s, add foreign key (team_id) references public.beb_merch_accounts', team_type, team_type);
  execute format('alter table public.beb_merch_orders alter column team_id type %s using team_id::%s, add foreign key (team_id) references public.beb_merch_accounts', team_type, team_type);
end;
$$;

create view public.beb_merch_balances with (security_invoker = true) as
with funding as (
  select team_id, sum(amount) as funded from public.beb_merch_payments group by team_id
), reversals as (
  select p.team_id, sum(r.amount) as reversed
  from public.beb_merch_reversals r join public.beb_merch_payments p using (payment_ref)
  group by p.team_id
), orders as (
  select team_id, sum(total) filter (where status = 'reserved') as reserved,
    sum(total) filter (where status = 'fulfilled') as spent
  from public.beb_merch_orders group by team_id
)
select a.team_id, a.entry_confirmed,
  coalesce(f.funded, 0) - coalesce(r.reversed, 0) as net_funded,
  coalesce(o.reserved, 0) as reserved,
  coalesce(o.spent, 0) as spent,
  coalesce(f.funded, 0) - coalesce(r.reversed, 0)
    - coalesce(o.reserved, 0) - coalesce(o.spent, 0) as balance
from public.beb_merch_accounts a
left join funding f using (team_id)
left join reversals r using (team_id)
left join orders o using (team_id);

-- Call only after verifying the processor payment and matching its immutable checkout metadata.
-- A late payment following withdrawal is retained for reconciliation; orders remain blocked.
create function public.beb_merch_post_payment(
  p_team public.beb_merch_accounts.team_id%type, p_reference text, p_amount bigint
) returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  perform 1 from public.beb_merch_accounts where team_id = p_team for update;
  if not found then raise exception 'Unknown merchandise account'; end if;

  insert into public.beb_merch_payments(payment_ref, team_id, amount)
    values (p_reference, p_team, p_amount) on conflict do nothing;

  if not exists (
    select 1 from public.beb_merch_payments
    where payment_ref = p_reference and team_id = p_team and amount = p_amount
  ) then raise exception 'Conflicting payment reference'; end if;
end;
$$;

create function public.beb_merch_post_reversal(
  p_payment text, p_reference text, p_amount bigint
) returns void language plpgsql security definer set search_path = pg_catalog as $$
declare payment public.beb_merch_payments%rowtype;
begin
  select * into strict payment from public.beb_merch_payments where payment_ref = p_payment;
  perform 1 from public.beb_merch_accounts where team_id = payment.team_id for update;

  insert into public.beb_merch_reversals(reversal_ref, payment_ref, amount)
    values (p_reference, p_payment, p_amount) on conflict do nothing;

  if not exists (
    select 1 from public.beb_merch_reversals
    where reversal_ref = p_reference and payment_ref = p_payment and amount = p_amount
  ) then raise exception 'Conflicting reversal reference'; end if;

  if (select sum(amount) from public.beb_merch_reversals where payment_ref = p_payment) > payment.amount
  then raise exception 'Reversals exceed the original payment'; end if;
end;
$$;

-- The server must verify team ownership, catalog pricing, shipping and tax before calling.
create function public.beb_merch_reserve(
  p_team public.beb_merch_accounts.team_id%type, p_order uuid,
  p_subtotal bigint, p_tax bigint, p_shipping bigint, p_voucher jsonb
) returns void language plpgsql security definer set search_path = pg_catalog as $$
declare account public.beb_merch_accounts%rowtype;
declare existing public.beb_merch_orders%rowtype;
begin
  select * into strict account from public.beb_merch_accounts where team_id = p_team for update;
  select * into existing from public.beb_merch_orders where order_id = p_order;
  if found then
    if (existing.team_id, existing.subtotal, existing.tax, existing.shipping, existing.voucher)
        is distinct from (p_team, p_subtotal, p_tax, p_shipping, p_voucher)
    then raise exception 'Conflicting order reference'; end if;
    return;
  end if;

  if not account.entry_confirmed then raise exception 'Paid race entry required'; end if;
  if (select balance from public.beb_merch_balances where team_id = p_team)
      < p_subtotal::numeric + p_tax + p_shipping
  then raise exception 'Insufficient merchandise credit'; end if;

  insert into public.beb_merch_orders(order_id, team_id, subtotal, tax, shipping, voucher)
    values (p_order, p_team, p_subtotal, p_tax, p_shipping, p_voucher);
end;
$$;

create function public.beb_merch_close_order(p_order uuid, p_status text)
returns void language plpgsql security definer set search_path = pg_catalog as $$
declare existing public.beb_merch_orders%rowtype;
declare can_fulfill boolean;
begin
  if p_status is null or p_status not in ('fulfilled', 'cancelled')
  then raise exception 'Invalid order status'; end if;

  select * into strict existing from public.beb_merch_orders where order_id = p_order;
  select entry_confirmed into strict can_fulfill from public.beb_merch_accounts
    where team_id = existing.team_id for update;
  select * into strict existing from public.beb_merch_orders where order_id = p_order;
  if existing.status = p_status then return; end if;
  if existing.status <> 'reserved' then raise exception 'Order is already closed'; end if;

  if p_status = 'fulfilled' and (not can_fulfill or
    (select balance from public.beb_merch_balances where team_id = existing.team_id) < 0)
  then raise exception 'Order needs reconciliation'; end if;

  update public.beb_merch_orders set status = p_status, closed_at = statement_timestamp()
    where order_id = p_order;
end;
$$;

-- Supabase grants broad defaults in public. Keep the ledger private.
alter table public.beb_merch_accounts enable row level security;
alter table public.beb_merch_payments enable row level security;
alter table public.beb_merch_reversals enable row level security;
alter table public.beb_merch_orders enable row level security;
revoke all on public.beb_merch_accounts, public.beb_merch_payments,
  public.beb_merch_reversals, public.beb_merch_orders, public.beb_merch_balances
  from public, anon, authenticated, service_role;
grant select on public.beb_merch_accounts, public.beb_merch_payments,
  public.beb_merch_reversals, public.beb_merch_orders, public.beb_merch_balances to service_role;
grant insert (team_id, entry_confirmed), update (entry_confirmed)
  on public.beb_merch_accounts to service_role;

revoke execute on function
  public.beb_merch_post_payment(public.beb_merch_accounts.team_id%type, text, bigint),
  public.beb_merch_post_reversal(text, text, bigint),
  public.beb_merch_reserve(public.beb_merch_accounts.team_id%type, uuid, bigint, bigint, bigint, jsonb),
  public.beb_merch_close_order(uuid, text) from public, anon, authenticated;

grant execute on function
  public.beb_merch_post_payment(public.beb_merch_accounts.team_id%type, text, bigint),
  public.beb_merch_post_reversal(text, text, bigint),
  public.beb_merch_reserve(public.beb_merch_accounts.team_id%type, uuid, bigint, bigint, bigint, jsonb),
  public.beb_merch_close_order(uuid, text) to service_role;

-- 202612060002_beb_merchandise_catalog.sql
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

-- 202612060003_beb_merchandise_admin.sql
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

-- 202612060004_beb_funding_eligibility.sql
alter table public.beb_merch_accounts
  add column funding_active boolean not null default false;

create table public.beb_funding_audit as
select team_id from public.beb_merch_accounts with no data;
alter table public.beb_funding_audit
  alter column team_id set not null,
  add foreign key (team_id) references public.beb_merch_accounts,
  add column id uuid primary key default gen_random_uuid(),
  add column actor uuid not null,
  add column event text not null check (event in ('entry_confirmed','entry_revoked','funding_activated','funding_paused')),
  add column signed_name text,
  add column terms_version text,
  add column recorded_at timestamptz not null default now(),
  add check (
    (event = 'funding_activated' and signed_name is not null and terms_version is not null)
    or (event <> 'funding_activated' and signed_name is null and terms_version is null)
  );

alter table public.beb_funding_audit enable row level security;
revoke all on public.beb_funding_audit from public, anon, authenticated, service_role;
grant select on public.beb_funding_audit to service_role;

-- BEB staff confirms entry after checking full payment and registration.
create function public.beb_funding_confirm_entry(
  p_team public.beb_merch_accounts.team_id%type, p_confirmed boolean
) returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;
  if p_confirmed is null then raise exception 'Confirmation required'; end if;

  insert into public.beb_merch_accounts as a (team_id, entry_confirmed)
  values (p_team, p_confirmed)
  on conflict (team_id) do update
    set entry_confirmed = excluded.entry_confirmed,
        funding_active = excluded.entry_confirmed and a.funding_active
    where a.entry_confirmed is distinct from excluded.entry_confirmed;

  if found then
    insert into public.beb_funding_audit(team_id, actor, event)
    values (p_team, auth.uid(), case when p_confirmed then 'entry_confirmed' else 'entry_revoked' end);
  end if;
end;
$$;

create function public.beb_funding_set_active(
  p_team public.beb_merch_accounts.team_id%type, p_active boolean,
  p_signed_name text default null, p_terms_version text default null
) returns void language plpgsql security definer set search_path = pg_catalog as $$
begin
  if p_active is null then raise exception 'Funding status required'; end if;
  if not exists (select 1 from public.teams where id = p_team and owner_id = auth.uid())
  then raise exception 'Team owner required'; end if;

  -- Bind the first acceptance to the terms approved for staging review.
  if p_active and (
    p_terms_version is distinct from 'team-credit-v1' or
    coalesce(length(btrim(p_signed_name)), 0) not between 2 and 120
  ) then raise exception 'Signed current team credit terms required'; end if;

  update public.beb_merch_accounts a set funding_active = p_active
  where a.team_id = p_team and (
    not p_active or (a.entry_confirmed and exists (
      select 1 from public.teams where id = p_team and status = 'published'
    ))
  );
  if not found then raise exception 'A confirmed entry and published team profile are required'; end if;

  insert into public.beb_funding_audit(team_id, actor, event, signed_name, terms_version)
  values (p_team, auth.uid(), case when p_active then 'funding_activated' else 'funding_paused' end,
    case when p_active then btrim(p_signed_name) end, case when p_active then p_terms_version end);
end;
$$;

-- Public pages and future checkout initialization use the same authoritative gate.
create function public.beb_funding_is_active(p_team public.beb_merch_accounts.team_id%type)
returns boolean language sql stable security definer set search_path = pg_catalog as $$
  select exists (
    select 1 from public.teams t join public.beb_merch_accounts a on a.team_id = t.id
    where t.id = p_team and t.status = 'published' and a.entry_confirmed and a.funding_active
  );
$$;

revoke execute on function
  public.beb_funding_confirm_entry(public.beb_merch_accounts.team_id%type, boolean),
  public.beb_funding_set_active(public.beb_merch_accounts.team_id%type, boolean, text, text),
  public.beb_funding_is_active(public.beb_merch_accounts.team_id%type)
  from public, anon, authenticated;
grant execute on function
  public.beb_funding_confirm_entry(public.beb_merch_accounts.team_id%type, boolean),
  public.beb_funding_set_active(public.beb_merch_accounts.team_id%type, boolean, text, text)
  to authenticated;
grant execute on function public.beb_funding_is_active(public.beb_merch_accounts.team_id%type)
  to anon, authenticated, service_role;

-- 202612060005_beb_funding_staff_queue.sql
create function public.beb_funding_staff_queue()
returns jsonb language plpgsql stable security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'team_id', t.id,
      'name', t.team_name,
      'profile_status', t.status,
      'entry_confirmed', coalesce(a.entry_confirmed, false),
      'funding_active', coalesce(t.status = 'published' and a.entry_confirmed and a.funding_active, false),
      'net_funded', coalesce(b.net_funded, 0),
      'available', greatest(coalesce(b.balance, 0), 0),
      'reserved', coalesce(b.reserved, 0),
      'spent', coalesce(b.spent, 0),
      'shortfall', greatest(-coalesce(b.balance, 0), 0),
      'signed_name', acceptance.signed_name,
      'terms_version', acceptance.terms_version,
      'signed_at', acceptance.recorded_at
    ) order by t.team_name, t.id)
    from public.teams t
    left join public.beb_merch_accounts a on a.team_id = t.id
    left join public.beb_merch_balances b on b.team_id = t.id
    left join lateral (
      select signed_name, terms_version, recorded_at
      from public.beb_funding_audit
      where team_id = t.id and event = 'funding_activated'
      order by recorded_at desc, id desc limit 1
    ) acceptance on true
  ), '[]'::jsonb);
end;
$$;

create index beb_funding_audit_latest_acceptance
  on public.beb_funding_audit (team_id, recorded_at desc, id desc)
  where event = 'funding_activated';

revoke execute on function public.beb_funding_staff_queue() from public, anon, authenticated;
grant execute on function public.beb_funding_staff_queue() to authenticated;

-- 202612060006_beb_funding_owner_status.sql
create function public.beb_funding_owner_status(p_team public.beb_merch_accounts.team_id%type)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select jsonb_build_object(
    'entry_confirmed', coalesce(a.entry_confirmed, false),
    'profile_published', coalesce(t.status = 'published', false),
    'funding_active', coalesce(a.funding_active, false),
    'accepting_contributions', public.beb_funding_is_active(t.id)
  )
  from public.teams t left join public.beb_merch_accounts a on a.team_id = t.id
  where t.id = p_team and t.owner_id = auth.uid();
$$;

revoke execute on function public.beb_funding_owner_status(public.beb_merch_accounts.team_id%type)
  from public, anon, authenticated;
grant execute on function public.beb_funding_owner_status(public.beb_merch_accounts.team_id%type)
  to authenticated;

-- 202612060007_beb_funding_public_summary.sql
create function public.beb_funding_public_summary(p_team public.beb_merch_accounts.team_id%type)
returns jsonb language sql stable security definer set search_path = pg_catalog as $$
  select jsonb_build_object('name', t.team_name, 'net_funded', b.net_funded)
  from public.teams t
  join public.beb_merch_balances b on b.team_id = t.id
  where t.id = p_team and public.beb_funding_is_active(t.id);
$$;

revoke execute on function public.beb_funding_public_summary(public.beb_merch_accounts.team_id%type)
  from public, anon, authenticated;
grant execute on function public.beb_funding_public_summary(public.beb_merch_accounts.team_id%type)
  to anon, authenticated;

-- 202612060008_beb_contribution_checkout.sql
create table public.beb_contribution_checkouts as
select team_id from public.beb_merch_accounts with no data;
alter table public.beb_contribution_checkouts
  alter column team_id set not null,
  add foreign key (team_id) references public.beb_merch_accounts,
  add column id uuid primary key,
  add column amount bigint not null check (amount between 1 and 100000000),
  add column currency text not null default 'usd' check (currency = 'usd'),
  add column terms_version text not null,
  add column accepted_at timestamptz not null default clock_timestamp(),
  add column processor text,
  add column processor_payment_id text,
  add column ledger_payment_ref text unique references public.beb_merch_payments,
  add column paid_at timestamptz,
  add column funding_active_at_posting boolean,
  add unique (processor, processor_payment_id);

alter table public.beb_contribution_checkouts enable row level security;
revoke all on public.beb_contribution_checkouts from public, anon, authenticated, service_role;
grant select on public.beb_contribution_checkouts to service_role;

-- The checkout endpoint supplies a stable request UUID and requires explicit acceptance.
-- The processor adapter enforces the processor's supported amount limits.
create function public.beb_contribution_start(
  p_checkout uuid, p_team public.beb_merch_accounts.team_id%type,
  p_amount bigint, p_terms_version text, p_accepted boolean
) returns uuid language plpgsql security definer set search_path = pg_catalog as $$
declare existing public.beb_contribution_checkouts%rowtype;
begin
  if p_accepted is distinct from true or p_terms_version is distinct from 'contributor-v1'
  then raise exception 'Current Contributor Terms must be accepted'; end if;

  select * into existing from public.beb_contribution_checkouts where id = p_checkout;
  if found and (existing.team_id, existing.amount, existing.terms_version)
      is distinct from (p_team, p_amount, p_terms_version)
  then raise exception 'Conflicting checkout reference'; end if;

  if not public.beb_funding_is_active(p_team)
  then raise exception 'Team funding is closed'; end if;
  if existing.paid_at is not null then raise exception 'Checkout is already paid'; end if;

  insert into public.beb_contribution_checkouts(id, team_id, amount, terms_version)
    values (p_checkout, p_team, p_amount, p_terms_version)
    on conflict (id) do nothing;

  -- Re-read after an insert conflict so concurrent retries cannot change the request.
  select * into strict existing from public.beb_contribution_checkouts where id = p_checkout;
  if (existing.team_id, existing.amount, existing.terms_version)
      is distinct from (p_team, p_amount, p_terms_version)
  then raise exception 'Conflicting checkout reference'; end if;
  if existing.paid_at is not null then raise exception 'Checkout is already paid'; end if;

  return p_checkout;
end;
$$;

-- Only the verified processor adapter may call this function after a successful payment.
-- A late success remains traceable, including whether the team was still accepting support.
create function public.beb_contribution_post_payment(
  p_checkout uuid, p_processor text, p_payment text, p_amount bigint, p_currency text
) returns void language plpgsql security definer set search_path = pg_catalog as $$
declare checkout public.beb_contribution_checkouts%rowtype;
declare ledger_ref text := 'contribution:' || p_checkout;
begin
  if p_processor is null or p_processor !~ '^[a-z0-9_-]{1,32}$'
    or coalesce(length(btrim(p_payment)), 0) not between 1 and 180
  then raise exception 'Valid processor payment reference required'; end if;

  select * into strict checkout from public.beb_contribution_checkouts where id = p_checkout for update;
  if (checkout.amount, checkout.currency) is distinct from (p_amount, p_currency)
  then raise exception 'Processor amount or currency does not match checkout'; end if;

  if checkout.paid_at is not null then
    if (checkout.processor, checkout.processor_payment_id) is distinct from (p_processor, p_payment)
    then raise exception 'Checkout already has a different payment'; end if;
    return;
  end if;

  perform public.beb_merch_post_payment(checkout.team_id, ledger_ref, checkout.amount);
  update public.beb_contribution_checkouts
    set processor = p_processor, processor_payment_id = p_payment, ledger_payment_ref = ledger_ref,
        paid_at = clock_timestamp(), funding_active_at_posting = public.beb_funding_is_active(checkout.team_id)
    where id = p_checkout;
end;
$$;

create function public.beb_contribution_post_reversal(
  p_processor text, p_payment text, p_reversal text, p_amount bigint, p_currency text
) returns void language plpgsql security definer set search_path = pg_catalog as $$
declare checkout public.beb_contribution_checkouts%rowtype;
begin
  if coalesce(length(btrim(p_reversal)), 0) not between 1 and 180
  then raise exception 'Valid processor reversal reference required'; end if;

  select * into strict checkout from public.beb_contribution_checkouts
  where processor = p_processor and processor_payment_id = p_payment;
  if checkout.currency is distinct from p_currency
  then raise exception 'Processor currency does not match checkout'; end if;

  perform public.beb_merch_post_reversal(checkout.ledger_payment_ref,
    'contribution:' || checkout.processor || ':' || p_reversal, p_amount);
end;
$$;

revoke execute on function
  public.beb_contribution_start(uuid, public.beb_merch_accounts.team_id%type, bigint, text, boolean),
  public.beb_contribution_post_payment(uuid, text, text, bigint, text),
  public.beb_contribution_post_reversal(text, text, text, bigint, text)
  from public, anon, authenticated;
grant execute on function
  public.beb_contribution_start(uuid, public.beb_merch_accounts.team_id%type, bigint, text, boolean),
  public.beb_contribution_post_payment(uuid, text, text, bigint, text),
  public.beb_contribution_post_reversal(text, text, text, bigint, text)
  to service_role;

-- 202612060009_beb_contribution_reconciliation.sql
create function public.beb_contribution_staff_report(p_limit integer default 50)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog as $$
begin
  if auth.uid() is null or public.is_beb_admin() is distinct from true
  then raise exception 'BEB admin required'; end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'checkout_id', c.id, 'team_id', c.team_id, 'team_name', t.team_name,
      'amount', c.amount, 'currency', c.currency, 'terms_version', c.terms_version,
      'accepted_at', c.accepted_at, 'paid_at', c.paid_at, 'processor', c.processor,
      'processor_payment_id', c.processor_payment_id, 'ledger_payment_ref', c.ledger_payment_ref,
      'funding_active_at_posting', c.funding_active_at_posting,
      'net_credit', case when c.paid_at is null then 0 else c.amount - coalesce(r.total, 0) end,
      'reversals', coalesce(r.items, '[]'::jsonb)
    ) order by c.accepted_at desc, c.id desc)
    from (
      select * from public.beb_contribution_checkouts
      order by accepted_at desc, id desc
      limit least(greatest(coalesce(p_limit, 50), 1), 200)
    ) c
    join public.teams t on t.id = c.team_id
    left join lateral (
      select sum(amount) as total, jsonb_agg(
        jsonb_build_object('reference', reversal_ref, 'amount', amount, 'posted_at', posted_at)
        order by posted_at, reversal_ref
      ) as items
      from public.beb_merch_reversals where payment_ref = c.ledger_payment_ref
    ) r on true
  ), '[]'::jsonb);
end;
$$;

create index beb_contribution_checkouts_recent
  on public.beb_contribution_checkouts (accepted_at desc, id desc);

revoke execute on function public.beb_contribution_staff_report(integer)
  from public, anon, authenticated;
grant execute on function public.beb_contribution_staff_report(integer) to authenticated;

insert into public.teams (id, team_name, slug, status, hometown, car_year, car_model, racing_class, race_number, team_story, car_chassis, car_engine)
values ('be000000-0000-4000-8000-000000000001', 'BEB Sample Team', 'beb-sample-team', 'published',
        'Buttonwillow, CA', 2000, 'BMW 328i', 'Dreier', '99', 'A sample team for BEB staging.', 'E46', 'M52TU');

insert into public.beb_merch_products (name, category, variant, supplier, sku, supplier_cost, price, active)
values ('Sample crew shirt', 'apparel', 'Medium', 'BEB Test Supplier', 'STAGING-SHIRT-M', 1500, 3000, true);

commit;
