begin;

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

commit;
