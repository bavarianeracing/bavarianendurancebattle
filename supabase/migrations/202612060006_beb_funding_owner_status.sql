begin;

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

commit;
