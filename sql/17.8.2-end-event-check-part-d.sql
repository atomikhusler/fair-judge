-- ===============================================================================
-- STEP 5 (PART D): READ-ONLY END EVENT BLOCKER CHECK RPC (public.event_end_check)
-- (WRITE ONLY — DO NOT AUTO-RUN; owner runs in Supabase SQL Editor)
-- ===============================================================================
-- Creates public.event_end_check(p_token text, p_event_id uuid) returns jsonb.
-- Verifies organiser token via _fj_verify_org_token and event ownership via
-- upper(org_id) = upper(v_org_id), then returns:
--   { ok: true, blockers: public._fj_check_event_end_blockers(p_event_id) }
-- Does not modify any other function.
-- Ends with ONE read-only single-cell JSONB verification query (verify_17_8_2_part_d).
-- ===============================================================================

create or replace function public.event_end_check(
  p_token text,
  p_event_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_org_id text;
begin
  v_org_id := public._fj_verify_org_token(p_token, null);
  if v_org_id is null then
    return jsonb_build_object('ok', false, 'error', 'unauthorized');
  end if;

  if p_event_id is null or not exists (
    select 1
    from public.events
    where id = p_event_id
      and upper(org_id) = upper(v_org_id)
  ) then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  return jsonb_build_object(
    'ok', true,
    'blockers', public._fj_check_event_end_blockers(p_event_id)
  );
end;
$$;

revoke all on function public.event_end_check(text, uuid) from public;
grant execute on function public.event_end_check(text, uuid) to anon, authenticated;

-- PART D VERIFICATION (read-only, returns ONE jsonb cell)
with fn as (
  select p.oid, p.prosecdef, p.proacl, pg_get_functiondef(p.oid) as def
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.proname = 'event_end_check'
    and pg_get_function_identity_arguments(p.oid) = 'p_token text, p_event_id uuid'
)
select jsonb_build_object(
  'part', 'verify_17_8_2_part_d',
  'exists', exists (select 1 from fn),
  'security_definer', coalesce((select prosecdef from fn limit 1), false),
  'calls_blocker_fn', coalesce((
    select position('_fj_check_event_end_blockers' in def) > 0 from fn limit 1
  ), false),
  'checks_org_ownership', coalesce((
    select position('upper(org_id) = upper(v_org_id)' in def) > 0 from fn limit 1
  ), false),
  'revoked_from_public', coalesce((
    select proacl is not null
      and not exists (select 1 from unnest(proacl) a where a::text like '=X/%')
    from fn limit 1
  ), false),
  'granted_to_anon', coalesce((
    select has_function_privilege('anon', oid, 'execute') from fn limit 1
  ), false),
  'granted_to_authenticated', coalesce((
    select has_function_privilege('authenticated', oid, 'execute') from fn limit 1
  ), false)
) as verify_17_8_2_part_d;
