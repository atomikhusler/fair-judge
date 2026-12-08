-- ===============================================================================
-- STEP 9 (D2): LEGACY ENDED-EVENT TIE RESOLUTION (public.tie_round_resolve_ended)
-- (WRITE ONLY — DO NOT AUTO-RUN; owner runs in Supabase SQL Editor)
-- ===============================================================================
-- Dedicated RPC for resolving an unresolved tie on an already-ended event
-- (status = 'ended', is_archived = false) with a mandatory written reason
-- (3..300 chars). Allowed rules: 'countback', 'olympic', 'shared' (no recompete).
-- Leaves tie_round_apply_auto, tie_round_open, tie_round_publish,
-- tie_round_reopen, tie_event_close_shared, _fj_check_event_end_blockers,
-- event_update, and event_end_check completely untouched.
-- chk_tie_audit_action already allows apply_countback / apply_olympic /
-- apply_shared (no constraint change needed); outcome is 'resolved_after_event_end'.
-- Ends with ONE read-only single-cell JSONB verification query (verify_17_8_5).
-- ===============================================================================

create or replace function public.tie_round_resolve_ended(
  p_token text,
  p_event_id uuid,
  p_group_key text,
  p_rule text,
  p_reason text,
  p_actor_label text default 'Organiser',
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
  v_reason text;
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

  v_reason := btrim(
    regexp_replace(
      replace(replace(regexp_replace(coalesce(p_reason, ''), '<[^>]*>', '', 'g'), '<', ''), '>', ''),
      '[\r\n\t]+', ' ', 'g'
    )
  );
  if char_length(v_reason) < 3 or char_length(v_reason) > 300 then
    return jsonb_build_object('ok', false, 'error', 'invalid_reason', 'message', 'A written reason between 3 and 300 characters is required.');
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

  -- Lock parent event row to serialize tie mutations; never mutate events.status
  select * into v_event from public.events
  where id = p_event_id and upper(org_id) = upper(v_org_id)
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found', 'message', 'Event not found or access denied.');
  end if;

  -- Strictly require status = 'ended' and not archived (refuse active, paused, draft, upcoming, archived)
  if coalesce(v_event.is_archived, false) = true or lower(coalesce(v_event.status, '')) <> 'ended' then
    return jsonb_build_object('ok', false, 'error', 'event_not_ended', 'message', 'Post-end tie resolution is only available for ended events.');
  end if;

  -- Stale guard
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

  -- Server-side tie detection from sealed scores
  select * into v_group
  from public._fj_detect_event_tie_groups(v_event.id)
  where group_key = v_group_key
  limit 1;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'tie_not_found', 'message', 'No unresolved tie group matches this selection.');
  end if;

  -- Shared 1st place requires explicit continuous or standard mode
  if v_rule = 'shared' and v_group.tied_rank = 1 then
    if v_shared_first_mode is null or v_shared_first_mode not in ('continuous', 'standard') then
      return jsonb_build_object('ok', false, 'error', 'invalid_input', 'message', 'Shared 1st place requires continuous or standard mode.');
    end if;
  else
    v_shared_first_mode := null;
  end if;

  -- Enforce method_locked for any existing fresh published round on this group
  select * into v_existing from public.tie_rounds
  where event_id = v_event.id and group_key = v_group_key and status in ('open', 'closed', 'published')
  for update;

  if found then
    if v_existing.status = 'open' then
      return jsonb_build_object('ok', false, 'error', 'open_tie_round_exists', 'round_id', v_existing.id, 'message', 'An open tie round already exists for this group.');
    end if;
    if v_existing.status = 'closed' then
      return jsonb_build_object('ok', false, 'error', 'closed_round_unpublished', 'round_id', v_existing.id, 'message', 'A closed tie round is awaiting publish for this group.');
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
    'before_ranks', v_before_ranks, 'after_ranks', v_after_ranks,
    'low_judge_warning', v_low_judge_warning, 'resolved_after_event_end', true
  ) || case when v_shared_first_mode is not null then jsonb_build_object('shared_first_mode', v_shared_first_mode) else '{}'::jsonb end;

  v_result := jsonb_build_object(
    'rule', v_rule, 'tied_rank', v_group.tied_rank, 'score_fingerprint', v_group.score_fingerprint,
    'resolved', not v_still_tied, 'still_tied', v_still_tied,
    'low_judge_warning', v_low_judge_warning, 'resolved_after_event_end', true, 'placements', v_placements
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

  -- Append immutable audit row with written reason and outcome = 'resolved_after_event_end'
  insert into public.tie_audit_log (
    org_id, event_id, event_name, round_id, group_key, action, rule, actor_label, preview_json, result_json, outcome, reason
  ) values (
    v_event.org_id, v_event.id, v_event.name, v_round.id, v_group.group_key,
    case when v_rule = 'countback' then 'apply_countback' when v_rule = 'olympic' then 'apply_olympic' else 'apply_shared' end,
    v_rule, v_actor, v_preview, v_result, 'resolved_after_event_end', v_reason
  );

  -- Remaining unresolved tied groups on this ended event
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

  return jsonb_build_object(
    'ok', true,
    'round', to_jsonb(v_round),
    'event_closed', true,
    'remaining_groups', v_remaining_groups,
    'pending_round_count', 0
  );
end;
$$;

revoke all on function public.tie_round_resolve_ended(text, uuid, text, text, text, text, text) from public;
grant execute on function public.tie_round_resolve_ended(text, uuid, text, text, text, text, text) to anon, authenticated;

-- ===============================================================================
-- READ-ONLY VERIFICATION QUERY (SINGLE-CELL JSONB)
-- ===============================================================================
with fn as (
  select p.oid, p.prosecdef, p.proacl, p.proconfig, pg_get_functiondef(p.oid) as def
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.proname = 'tie_round_resolve_ended'
    and pg_get_function_identity_arguments(p.oid) = 'p_token text, p_event_id uuid, p_group_key text, p_rule text, p_reason text, p_actor_label text, p_shared_first_mode text'
)
select jsonb_build_object(
  'part', 'verify_17_8_5',
  'fn_exists', exists (select 1 from fn),
  'security_definer', coalesce((select prosecdef from fn), false),
  'search_path_locked', exists (
    select 1 from fn, unnest(coalesce(proconfig, array[]::text[])) c
    where lower(c) like 'search_path=%public%extensions%'
  ),
  'requires_ended_only', coalesce((select def like '%event_not_ended%' and def like '%<> ''ended''%' from fn), false),
  'enforces_reason_3_300', coalesce((select def like '%invalid_reason%' and def like '%char_length(v_reason) < 3%' and def like '%char_length(v_reason) > 300%' from fn), false),
  'enforces_shared_first_mode', coalesce((select def like '%v_group.tied_rank = 1%' and def like '%v_shared_first_mode%' from fn), false),
  'enforces_method_locked', coalesce((select def like '%method_locked%' from fn), false),
  'logs_resolved_after_event_end', coalesce((select def like '%''resolved_after_event_end''%' and def like '%''resolved_after_event_end'', true%' from fn), false),
  'never_updates_events_status', coalesce((select def not ilike '%update public.events%' from fn), false),
  'revoked_from_public', exists (
    select 1 from fn
    where proacl is not null
      and not exists (select 1 from unnest(proacl) a where a::text like '=X/%')
  ),
  'granted_to_anon', coalesce((select has_function_privilege('anon', oid, 'execute') from fn), false),
  'granted_to_authenticated', coalesce((select has_function_privilege('authenticated', oid, 'execute') from fn), false)
) as verify_17_8_5;
