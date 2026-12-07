-- ===============================================================================
-- STEP 6: SHARED 1ST PLACE MODE (public.tie_round_apply_auto — 7-arg signature)
-- (WRITE ONLY — DO NOT AUTO-RUN; owner runs in Supabase SQL Editor)
-- ===============================================================================
-- Based on tie_round_apply_auto from Step 5 Part C1 (method_locked, stale guard,
-- and _fj_check_event_end_blockers). Drops the 6-arg overload and creates the
-- 7-arg version with p_shared_first_mode text default null.
-- When p_rule = 'shared' and tied_rank = 1, refuses unless p_shared_first_mode
-- is 'continuous' or 'standard' (error: invalid_input), and persists
-- shared_first_mode in preview_payload, result_payload, and tie_audit_log.
-- Ends with ONE read-only single-cell JSONB verification query (verify_17_8_4).
-- ===============================================================================

drop function if exists public.tie_round_apply_auto(text, uuid, text, text, text, boolean);

create or replace function public.tie_round_apply_auto(
  p_token text,
  p_event_id uuid,
  p_group_key text,
  p_rule text,
  p_actor_label text default 'Organiser',
  p_close_event boolean default false,
  p_shared_first_mode text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_org_id text;
  v_event public.events;
  v_rule text;
  v_group_key text;
  v_actor text;
  v_shared_first_mode text;
  v_stale_rounds jsonb;
  v_existing public.tie_rounds;
  v_group record;
  v_placements jsonb;
  v_before_ranks jsonb;
  v_after_ranks jsonb;
  v_still_tied boolean := false;
  v_low_judge_warning boolean := false;
  v_preview jsonb;
  v_result jsonb;
  v_round public.tie_rounds;
  v_remaining_groups jsonb := '[]'::jsonb;
  v_pending_rounds int := 0;
  v_event_closed boolean := false;
  v_elapsed int;
  v_blockers jsonb;
begin
  v_org_id := public._fj_verify_org_token(p_token, null);
  if v_org_id is null then
    return jsonb_build_object('ok', false, 'error', 'unauthorized', 'message', 'Session expired or invalid. Please sign in again.');
  end if;

  v_rule := lower(btrim(coalesce(p_rule, '')));
  if v_rule not in ('countback', 'olympic', 'shared') then
    return jsonb_build_object('ok', false, 'error', 'invalid_input', 'message', 'Tie rule must be countback, olympic, or shared.');
  end if;

  v_group_key := btrim(coalesce(p_group_key, ''));
  if v_group_key = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_input', 'message', 'Tie group key is required.');
  end if;

  v_shared_first_mode := nullif(lower(btrim(coalesce(p_shared_first_mode, ''))), '');
  if v_shared_first_mode is not null and v_shared_first_mode not in ('continuous', 'standard') then
    return jsonb_build_object('ok', false, 'error', 'invalid_input', 'message', 'Shared 1st mode must be continuous or standard.');
  end if;

  v_actor := left(
    btrim(regexp_replace(replace(replace(regexp_replace(coalesce(p_actor_label, ''), '<[^>]*>', '', 'g'), '<', ''), '>', ''), '[\r\n\t]+', ' ', 'g')),
    80
  );
  if v_actor = '' then v_actor := 'Organiser'; end if;

  -- Lock parent event row to serialize all tie mutations and close checks
  select * into v_event from public.events
  where id = p_event_id and upper(org_id) = upper(v_org_id)
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found', 'message', 'Event not found or access denied.');
  end if;

  if coalesce(v_event.is_archived, false) = true or lower(coalesce(v_event.status, '')) in ('ended', 'archived') then
    return jsonb_build_object('ok', false, 'error', 'event_ended', 'message', 'Cannot apply a tie rule on an ended or archived event.');
  end if;

  -- Stale guard: refuse any apply or close while a stale round exists on this event
  select coalesce(
    jsonb_agg(jsonb_build_object('round_id', st.round_id, 'group_key', st.group_key, 'status', st.status, 'reason', st.reason)),
    '[]'::jsonb
  ) into v_stale_rounds
  from public._fj_find_stale_tie_rounds(v_event.id) st;

  if jsonb_array_length(v_stale_rounds) > 0 then
    update public.tie_rounds r
    set is_stale = true, updated_at = now()
    where r.event_id = v_event.id
      and r.id in (select st.round_id from public._fj_find_stale_tie_rounds(v_event.id) st)
      and r.is_stale = false;
    return jsonb_build_object('ok', false, 'error', 'stale_round_present', 'message', 'A tie round is stale because sealed scores changed. Close it as stale first.', 'stale_rounds', v_stale_rounds);
  end if;

  -- Server-side tie detection from live sealed scores
  select * into v_group
  from public._fj_detect_event_tie_groups(v_event.id)
  where group_key = v_group_key
  limit 1;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'tie_not_found', 'message', 'No live tie group matches this selection.');
  end if;

  -- Shared 1st place requires explicit continuous or standard mode
  if v_rule = 'shared' and v_group.tied_rank = 1 then
    if v_shared_first_mode is null or v_shared_first_mode not in ('continuous', 'standard') then
      return jsonb_build_object('ok', false, 'error', 'invalid_input', 'message', 'Shared 1st place requires continuous or standard mode.');
    end if;
  else
    v_shared_first_mode := null;
  end if;

  -- Check active round on this group and enforce method lock after confirmation
  select * into v_existing from public.tie_rounds
  where event_id = v_event.id and group_key = v_group_key and status in ('open', 'closed', 'published')
  for update;

  if found then
    if v_existing.status = 'open' then
      return jsonb_build_object('ok', false, 'error', 'open_tie_round_exists', 'round_id', v_existing.id, 'message', 'An open re-compete round already exists for this tie group.');
    end if;
    if v_existing.status = 'closed' then
      return jsonb_build_object('ok', false, 'error', 'closed_round_unpublished', 'round_id', v_existing.id, 'message', 'A closed re-compete round is awaiting publish for this tie group.');
    end if;
    if v_existing.status = 'published'
       and coalesce(v_existing.is_stale, false) = false
       and coalesce(v_existing.score_fingerprint, '') = coalesce(v_group.score_fingerprint, '') then
      return jsonb_build_object('ok', false, 'error', 'method_locked', 'round_id', v_existing.id, 'rule', v_existing.rule, 'message', 'Method is locked.');
    end if;
  end if;

  -- Compute deterministic Countback, Olympic trim, or Shared placements strictly on server
  with members as (
    select
      (m->>'participant_id') as participant_id,
      (m->>'avg_score')::numeric as avg_score,
      (m->>'ballot_count')::int as ballot_count,
      array(select (x)::numeric from jsonb_array_elements_text(m->'scores_desc') as x) as scores_desc,
      (select coalesce(sum((x)::numeric), 0) from jsonb_array_elements_text(m->'scores_desc') as x) as sum_scores,
      (select max((x)::numeric) from jsonb_array_elements_text(m->'scores_desc') as x) as max_score,
      (select min((x)::numeric) from jsonb_array_elements_text(m->'scores_desc') as x) as min_score
    from jsonb_array_elements(v_group.member_scores) as m
  ),
  computed as (
    select
      mb.*,
      case
        when v_rule = 'olympic' and mb.ballot_count >= 3 then round((mb.sum_scores - mb.max_score - mb.min_score) / (mb.ballot_count - 2), 2)
        when v_rule = 'olympic' then mb.avg_score
        else null::numeric
      end as trimmed_avg
    from members mb
  ),
  ranked as (
    select
      c.*,
      case
        when v_rule = 'shared' then v_group.tied_rank
        when v_rule = 'countback' then v_group.tied_rank - 1 + rank() over (order by c.scores_desc desc)::int
        else v_group.tied_rank - 1 + rank() over (order by c.trimmed_avg desc)::int
      end as after_rank
    from computed c
  )
  select
    coalesce(jsonb_agg(jsonb_build_object(
      'participant_id', r.participant_id, 'before_rank', v_group.tied_rank, 'after_rank', r.after_rank,
      'base_avg', r.avg_score, 'ballot_count', r.ballot_count, 'scores_desc', to_jsonb(r.scores_desc), 'trimmed_avg', r.trimmed_avg
    ) order by r.after_rank asc, r.participant_id asc), '[]'::jsonb),
    coalesce(jsonb_agg(jsonb_build_object(
      'participant_id', r.participant_id, 'rank', v_group.tied_rank, 'avg_score', r.avg_score
    ) order by r.participant_id asc), '[]'::jsonb),
    coalesce(jsonb_agg(jsonb_build_object(
      'participant_id', r.participant_id, 'rank', r.after_rank, 'avg_score', coalesce(r.trimmed_avg, r.avg_score)
    ) order by r.after_rank asc, r.participant_id asc), '[]'::jsonb),
    exists (select 1 from ranked r2 group by r2.after_rank having count(*) >= 2),
    (v_rule = 'olympic' and exists (select 1 from ranked r3 where r3.ballot_count < 5))
  into v_placements, v_before_ranks, v_after_ranks, v_still_tied, v_low_judge_warning
  from ranked r;

  v_preview := jsonb_build_object(
    'rule', v_rule, 'tied_rank', v_group.tied_rank, 'tied_avg', v_group.tied_avg,
    'before_ranks', v_before_ranks, 'after_ranks', v_after_ranks, 'low_judge_warning', v_low_judge_warning
  ) || case when v_shared_first_mode is not null then jsonb_build_object('shared_first_mode', v_shared_first_mode) else '{}'::jsonb end;

  v_result := jsonb_build_object(
    'rule', v_rule, 'tied_rank', v_group.tied_rank, 'score_fingerprint', v_group.score_fingerprint,
    'resolved', not v_still_tied, 'still_tied', v_still_tied, 'low_judge_warning', v_low_judge_warning, 'placements', v_placements
  ) || case when v_shared_first_mode is not null then jsonb_build_object('shared_first_mode', v_shared_first_mode) else '{}'::jsonb end;

  if v_existing.id is not null and v_existing.status = 'published' then
    update public.tie_rounds
    set tied_rank = v_group.tied_rank, tied_participant_ids = v_group.tied_participant_ids, rule = v_rule,
        status = 'published', is_stale = false, score_fingerprint = v_group.score_fingerprint,
        preview_payload = v_preview, result_payload = v_result, closed_at = now(), published_at = now(), updated_at = now()
    where id = v_existing.id
    returning * into v_round;
  else
    insert into public.tie_rounds (
      org_id, event_id, group_key, tied_rank, tied_participant_ids, rule, status, is_stale,
      score_fingerprint, preview_payload, result_payload, opened_at, closed_at, published_at
    ) values (
      v_event.org_id, v_event.id, v_group.group_key, v_group.tied_rank, v_group.tied_participant_ids, v_rule, 'published', false,
      v_group.score_fingerprint, v_preview, v_result, now(), now(), now()
    )
    returning * into v_round;
  end if;

  -- Append exactly one immutable audit row (preview_json and result_json include shared_first_mode when set)
  insert into public.tie_audit_log (
    org_id, event_id, event_name, round_id, group_key, action, rule, actor_label, preview_json, result_json, outcome, reason
  ) values (
    v_event.org_id, v_event.id, v_event.name, v_round.id, v_group.group_key,
    case when v_rule = 'countback' then 'apply_countback' when v_rule = 'olympic' then 'apply_olympic' else 'apply_shared' end,
    v_rule, v_actor, v_preview, v_result,
    case when v_rule = 'shared' then 'shared_default' when v_still_tied then 'partial_or_shared' else 'resolved' end,
    ''
  );

  -- Compute remaining unresolved tied groups and any pending rounds
  select coalesce(
    jsonb_agg(jsonb_build_object('group_key', g.group_key, 'tied_rank', g.tied_rank, 'tied_participant_ids', to_jsonb(g.tied_participant_ids)) order by g.tied_rank asc),
    '[]'::jsonb
  ) into v_remaining_groups
  from public._fj_detect_event_tie_groups(v_event.id) g
  where not exists (
    select 1 from public.tie_rounds r
    where r.event_id = v_event.id and r.group_key = g.group_key and r.status = 'published'
      and coalesce(r.is_stale, false) = false and coalesce(r.score_fingerprint, '') = coalesce(g.score_fingerprint, '')
  );

  select count(*)::int into v_pending_rounds from public.tie_rounds
  where event_id = v_event.id and status in ('open', 'closed');

  if coalesce(p_close_event, false) = true and jsonb_array_length(v_remaining_groups) = 0 and v_pending_rounds = 0 then
    v_blockers := public._fj_check_event_end_blockers(v_event.id);
    if jsonb_typeof(v_blockers) = 'array' and jsonb_array_length(v_blockers) > 0 then
      return jsonb_build_object('ok', false, 'error', 'end_event_blocked', 'blockers', v_blockers, 'round', to_jsonb(v_round), 'event_closed', false);
    end if;

    if lower(coalesce(v_event.status, '')) not in ('ended', 'archived') then
      v_elapsed := coalesce(v_event.elapsed_seconds, 0)
        + case when v_event.started_at is not null then greatest(0, floor(extract(epoch from (now() - v_event.started_at)))::int) else 0 end;
      update public.events
      set status = 'ended', elapsed_seconds = v_elapsed, started_at = null, updated_at = now()
      where id = v_event.id
      returning * into v_event;
    end if;
    v_event_closed := true;
  end if;

  return jsonb_build_object(
    'ok', true, 'round', to_jsonb(v_round), 'event_closed', v_event_closed,
    'remaining_groups', v_remaining_groups, 'pending_round_count', v_pending_rounds
  );
end;
$$;

revoke all on function public.tie_round_apply_auto(text, uuid, text, text, text, boolean, text) from public;
grant execute on function public.tie_round_apply_auto(text, uuid, text, text, text, boolean, text) to anon, authenticated;

-- STEP 6 VERIFICATION (read-only, returns ONE jsonb cell)
with fns as (
  select p.oid, p.prosecdef, p.proacl, pg_get_function_identity_arguments(p.oid) as args, pg_get_functiondef(p.oid) as def
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'tie_round_apply_auto'
),
fn7 as (
  select * from fns where args = 'p_token text, p_event_id uuid, p_group_key text, p_rule text, p_actor_label text, p_close_event boolean, p_shared_first_mode text'
)
select jsonb_build_object(
  'part', 'verify_17_8_4',
  'old_6_arg_dropped', not exists (
    select 1 from fns where args = 'p_token text, p_event_id uuid, p_group_key text, p_rule text, p_actor_label text, p_close_event boolean'
  ),
  'new_7_arg_exists', exists (select 1 from fn7),
  'single_overload_only', (select count(*)::int = 1 from fns),
  'security_definer', coalesce((select prosecdef from fn7 limit 1), false),
  'enforces_shared_first_mode', exists (
    select 1 from fn7
    where position('p_shared_first_mode' in def) > 0
      and position('shared_first_mode' in def) > 0
      and position('''continuous''' in def) > 0
      and position('''standard''' in def) > 0
  ),
  'keeps_method_locked', exists (select 1 from fn7 where position('method_locked' in def) > 0),
  'keeps_stale_guard', exists (select 1 from fn7 where position('_fj_find_stale_tie_rounds' in def) > 0),
  'keeps_blocker_fn', exists (select 1 from fn7 where position('_fj_check_event_end_blockers' in def) > 0 and position('end_event_blocked' in def) > 0),
  'audit_log_has_result_json', exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'tie_audit_log' and column_name = 'result_json'
  ),
  'revoked_from_public', exists (
    select 1 from fn7
    where proacl is not null
      and not exists (select 1 from unnest(proacl) a where a::text like '=X/%')
      and has_function_privilege('anon', oid, 'execute')
      and has_function_privilege('authenticated', oid, 'execute')
  )
) as verify_17_8_4;
