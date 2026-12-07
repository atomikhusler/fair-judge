-- ===============================================================================
-- STEP 5 (PART B): SERVER-SIDE END EVENT BLOCKER ENFORCEMENT IN event_update
-- (WRITE ONLY — DO NOT AUTO-RUN; owner runs in Supabase SQL Editor)
-- ===============================================================================
-- Based strictly on the latest live definition of public.event_update
-- in sql/15.10-stage1-security-lock.sql (lines 332–378).
-- Changes only the ending step: when status moves to 'ended', calls
-- public._fj_check_event_end_blockers(p_event_id) and refuses with
-- { ok: false, error: 'end_event_blocked', blockers: [...] } if non-empty.
-- Ends with ONE read-only single-cell JSONB verification query (verify_17_8_2_part_b).
-- ===============================================================================

create or replace function public.event_update(
  p_token text,
  p_event_id uuid,
  p_updates jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_org_id text;
  v_row public.events;
  v_current_status text;
  v_blockers jsonb;
begin
  v_org_id := public._fj_verify_org_token(p_token, null);
  if v_org_id is null then
    return jsonb_build_object('ok', false, 'error', 'unauthorized', 'message', 'Session expired or invalid. Please sign in again.');
  end if;

  if p_updates ? 'status' and lower(coalesce(p_updates->>'status', '')) = 'ended' then
    select lower(coalesce(status, ''))
    into v_current_status
    from public.events
    where id = p_event_id and upper(org_id) = upper(v_org_id);

    if v_current_status is null then
      return jsonb_build_object('ok', false, 'error', 'not_found', 'message', 'Event not found or access denied.');
    end if;

    if v_current_status <> 'ended' then
      v_blockers := public._fj_check_event_end_blockers(p_event_id);
      if jsonb_typeof(v_blockers) = 'array' and jsonb_array_length(v_blockers) > 0 then
        return jsonb_build_object(
          'ok', false,
          'error', 'end_event_blocked',
          'blockers', v_blockers
        );
      end if;
    end if;
  end if;

  update public.events
  set
    name = case when p_updates ? 'name' then coalesce(nullif(btrim(p_updates->>'name'), ''), name) else name end,
    category = case when p_updates ? 'category' then p_updates->>'category' else category end,
    date = case when p_updates ? 'date' then p_updates->>'date' else date end,
    status = case when p_updates ? 'status' then coalesce(lower(p_updates->>'status'), status) else status end,
    started_at = case when p_updates ? 'started_at' then (nullif(p_updates->>'started_at', ''))::timestamptz else started_at end,
    elapsed_seconds = case when p_updates ? 'elapsed_seconds' then coalesce((p_updates->>'elapsed_seconds')::integer, elapsed_seconds) else elapsed_seconds end,
    rubric_schema = case when p_updates ? 'rubric_schema' then coalesce(p_updates->'rubric_schema', rubric_schema) else rubric_schema end,
    assigned_judges = case when p_updates ? 'assigned_judges' then (case when jsonb_typeof(p_updates->'assigned_judges') = 'array' then array(select jsonb_array_elements_text(p_updates->'assigned_judges')) else '{}'::text[] end) else assigned_judges end,
    assigned_participants = case when p_updates ? 'assigned_participants' then (case when jsonb_typeof(p_updates->'assigned_participants') = 'array' then array(select jsonb_array_elements_text(p_updates->'assigned_participants')) else '{}'::text[] end) else assigned_participants end,
    participant_sl_numbers = case when p_updates ? 'participant_sl_numbers' then coalesce(p_updates->'participant_sl_numbers', participant_sl_numbers) else participant_sl_numbers end,
    is_locked = case when p_updates ? 'is_locked' then coalesce((p_updates->>'is_locked')::boolean, is_locked) else is_locked end,
    is_archived = case when p_updates ? 'is_archived' then coalesce((p_updates->>'is_archived')::boolean, is_archived) else is_archived end,
    updated_at = now()
  where id = p_event_id and upper(org_id) = upper(v_org_id)
  returning * into v_row;

  if v_row.id is null then
    return jsonb_build_object('ok', false, 'error', 'not_found', 'message', 'Event not found or access denied.');
  end if;

  return jsonb_build_object('ok', true, 'data', to_jsonb(v_row));
end;
$$;

revoke all on function public.event_update(text, uuid, jsonb) from public;
grant execute on function public.event_update(text, uuid, jsonb) to anon, authenticated;

-- PART B VERIFICATION (read-only, returns ONE jsonb cell)
with fn as (
  select p.oid, p.prosecdef, pg_get_functiondef(p.oid) as def
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.proname = 'event_update'
    and pg_get_function_identity_arguments(p.oid) = 'p_token text, p_event_id uuid, p_updates jsonb'
)
select jsonb_build_object(
  'part', 'verify_17_8_2_part_b',
  'event_update_exists', exists (select 1 from fn),
  'event_update_security_definer', coalesce((select prosecdef from fn limit 1), false),
  'event_update_calls_blocker_fn', coalesce((
    select position('_fj_check_event_end_blockers' in def) > 0 from fn limit 1
  ), false),
  'event_update_returns_end_event_blocked', coalesce((
    select position('end_event_blocked' in def) > 0 from fn limit 1
  ), false),
  'event_update_returns_blockers_key', coalesce((
    select position('''blockers''' in def) > 0 from fn limit 1
  ), false),
  'event_update_checks_org_ownership', coalesce((
    select position('upper(org_id) = upper(v_org_id)' in def) > 0 from fn limit 1
  ), false)
) as verify_17_8_2_part_b;
