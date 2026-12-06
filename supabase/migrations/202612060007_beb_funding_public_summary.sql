begin;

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

commit;
