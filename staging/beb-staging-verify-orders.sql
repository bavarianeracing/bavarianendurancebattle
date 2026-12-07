-- BEB Staging only. The two test orders and ledger effects are rolled back.
begin;

do $$
declare
  team_id constant uuid := 'be000000-0000-4000-8000-000000000001';
  owner_uid uuid;
  admin_uid uuid;
  shirt_id uuid;
  quote_id uuid;
  voucher jsonb;
  baseline jsonb;
  current_state jsonb;
  final_status text;
  -- $30.00 merchandise, $2.55 illustrative tax, $0 shipping.
  total constant integer := 3255;
begin
  select t.owner_id into owner_uid from public.teams t
  where t.id = team_id and t.slug = 'beb-sample-team';
  if owner_uid is null or (select count(*) from public.beb_admins) <> 1 then
    raise exception 'Run only in BEB Staging with the sample owner and one test admin.';
  end if;
  select user_id into admin_uid from public.beb_admins;
  if owner_uid = admin_uid then raise exception 'Test admin and owner must be distinct.'; end if;

  perform set_config('request.jwt.claim.sub', owner_uid::text, true);
  select id into strict shirt_id from public.beb_merch_catalog()
  where name = 'Sample crew shirt' and variant = 'Large' and price = 3000;
  baseline := public.beb_merch_team_store(team_id);
  if coalesce((baseline->>'available')::numeric, 0) < total then
    raise exception 'The sample team needs at least $32.55 in available credit.';
  end if;

  foreach final_status in array array['cancelled', 'fulfilled'] loop
    perform set_config('request.jwt.claim.sub', owner_uid::text, true);
    quote_id := public.beb_merch_request_quote(team_id, shirt_id, 1, 'Test Only, 123 Example Street, Buttonwillow, CA');
    perform set_config('request.jwt.claim.sub', admin_uid::text, true);
    select item into strict voucher
    from jsonb_array_elements(public.beb_merch_staff_queue()) as item
    where item->>'id' = quote_id::text;
    if (voucher->>'team_id', voucher->>'variant', voucher->>'sku', (voucher->>'supplier_cost')::integer)
      is distinct from (team_id::text, 'Large'::text, 'STAGING-SHIRT-L'::text, 1500)
    then raise exception 'Supplier voucher did not match the Large shirt and sample team.'; end if;
    perform public.beb_merch_staff_quote(quote_id, 255, 0, 3000);

    perform set_config('request.jwt.claim.sub', owner_uid::text, true);
    perform public.beb_merch_accept_quote(quote_id);
    current_state := public.beb_merch_team_store(team_id);
    if (current_state->>'available')::numeric is distinct from (baseline->>'available')::numeric - total
      or (current_state->>'reserved')::numeric is distinct from (baseline->>'reserved')::numeric + total
      or (current_state->>'spent')::numeric is distinct from (baseline->>'spent')::numeric
    then raise exception 'Accepting the quote did not reserve exactly $32.55.'; end if;

    perform set_config('request.jwt.claim.sub', admin_uid::text, true);
    if final_status = 'fulfilled' and to_regprocedure('public.beb_merch_staff_fulfill(uuid,text,text,text)') is not null then
      perform public.beb_merch_staff_fulfill(quote_id, 'TEST-INVOICE', 'Test Carrier', 'TEST-TRACKING');
    else
      perform public.beb_merch_staff_close(quote_id, final_status);
    end if;
    perform set_config('request.jwt.claim.sub', owner_uid::text, true);
    current_state := public.beb_merch_team_store(team_id);

    if (current_state->>'reserved')::numeric is distinct from (baseline->>'reserved')::numeric
      or (current_state->>'available')::numeric is distinct from
        (baseline->>'available')::numeric - (case when final_status = 'fulfilled' then total else 0 end)
      or (current_state->>'spent')::numeric is distinct from
        (baseline->>'spent')::numeric + (case when final_status = 'fulfilled' then total else 0 end)
    then raise exception 'Unexpected balance after %.', final_status; end if;
  end loop;
end;
$$;

rollback;
select 'PASS: Large SKU, quote reservation, cancellation and fulfillment. Test changes rolled back.' as result;
