begin;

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

commit;
