begin;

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

commit;
