begin;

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

commit;
