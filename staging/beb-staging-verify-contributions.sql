-- Run in BEB Staging after the sample team activates funding.
-- Simulated notifications only. All changes are rolled back.
begin;

do $$
declare
  sample_team constant uuid := 'be000000-0000-4000-8000-000000000001';
  paid_checkout constant uuid := gen_random_uuid();
  unpaid_checkout constant uuid := gen_random_uuid();
  payment_ref constant text := paid_checkout::text;
  original_total numeric;
begin
  if not exists (select 1 from public.teams t where t.id = sample_team and t.slug = 'beb-sample-team')
     or public.beb_funding_is_active(sample_team) is distinct from true then
    raise exception 'The BEB Staging sample campaign must be active.';
  end if;

  original_total := (public.beb_funding_public_summary(sample_team)->>'net_funded')::numeric;

  perform public.beb_contribution_start(paid_checkout, sample_team, 10000, 'contributor-v1', true);
  perform public.beb_contribution_start(unpaid_checkout, sample_team, 10000, 'contributor-v1', true);
  if (public.beb_funding_public_summary(sample_team)->>'net_funded')::numeric is distinct from original_total then
    raise exception 'An unpaid checkout changed team funding.';
  end if;

  perform public.beb_contribution_post_payment(paid_checkout, 'staging', payment_ref, 10000, 'usd');
  perform public.beb_contribution_post_payment(paid_checkout, 'staging', payment_ref, 10000, 'usd');
  if (public.beb_funding_public_summary(sample_team)->>'net_funded')::numeric is distinct from original_total + 10000 then
    raise exception 'The successful payment did not credit the team exactly once.';
  end if;

  perform public.beb_contribution_post_reversal('staging', payment_ref, payment_ref, 2500, 'usd');
  perform public.beb_contribution_post_reversal('staging', payment_ref, payment_ref, 2500, 'usd');
  if (public.beb_funding_public_summary(sample_team)->>'net_funded')::numeric is distinct from original_total + 7500 then
    raise exception 'The partial refund did not reduce funding exactly once.';
  end if;
end;
$$;

rollback;
select 'PASS: Unpaid checkout, duplicate payment and duplicate partial refund. Test changes rolled back.' as result;
