begin;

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

commit;
