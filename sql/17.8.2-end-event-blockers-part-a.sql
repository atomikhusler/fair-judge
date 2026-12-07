-- ===============================================================================
-- STEP 5 (PART A): PRIZE PLACES PERSISTENCE & END-EVENT BLOCKER FUNCTION
-- (WRITE ONLY — DO NOT AUTO-RUN; owner runs in Supabase SQL Editor)
-- ===============================================================================
-- Adds:
--   1. public.organizations.prize_places column (integer, default 3, check in (3, 5))
--   2. Updated public.org_update (based strictly on sql/17.7.0-tie-management.sql)
--      to validate and persist prize_places
--   3. Internal helper public._fj_check_event_end_blockers(p_event_id uuid)
--      returning a jsonb array of exact approved blocker strings
-- Ends with ONE read-only single-cell JSONB verification query (verify_17_8_2_part_a).
-- ===============================================================================

-- 1. Add organizations.prize_places (3 or 5, default 3)
alter table public.organizations
  add column if not exists prize_places integer not null default 3;

alter table public.organizations
  alter column prize_places set default 3;

update public.organizations
set prize_places = 3
where prize_places is null or prize_places not in (3, 5);

alter table public.organizations
  drop constraint if exists chk_organizations_prize_places;

alter table public.organizations
  add constraint chk_organizations_prize_places
  check (prize_places in (3, 5));

-- 2. Update public.org_update from latest live definition (sql/17.7.0-tie-management.sql)
create or replace function public.org_update(
  p_token text,
  p_org_id text,
  p_updates jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_org_id text;
  v_row public.organizations;
  v_clean_ticker text;
  v_interval int;
  v_tie_rule text;
  v_prize_places int;
begin
  v_org_id := public._fj_verify_org_token(p_token, p_org_id);
  if v_org_id is null then
    return jsonb_build_object(
      'ok', false,
      'error', 'unauthorized',
      'message', 'Session expired or invalid. Please sign in again.'
    );
  end if;

  if p_updates ? 'projector_ticker_text' then
    v_clean_ticker := coalesce(p_updates->>'projector_ticker_text', '');
    v_clean_ticker := regexp_replace(v_clean_ticker, '<[^>]*>', '', 'g');
    v_clean_ticker := replace(replace(v_clean_ticker, '<', ''), '>', '');
    v_clean_ticker := regexp_replace(v_clean_ticker, '[\r\n\t]+', ' ', 'g');
    v_clean_ticker := left(btrim(v_clean_ticker), 120);
  end if;

  if p_updates ? 'projector_carousel_interval' then
    v_interval := greatest(15, least(180, coalesce((p_updates->>'projector_carousel_interval')::int, 60)));
  end if;

  if p_updates ? 'tie_rule' then
    v_tie_rule := lower(btrim(coalesce(p_updates->>'tie_rule', '')));
    if v_tie_rule not in ('countback', 'olympic', 'recompete') then
      return jsonb_build_object(
        'ok', false,
        'error', 'invalid_input',
        'message', 'Tie rule must be countback, olympic, or recompete.'
      );
    end if;
  end if;

  if p_updates ? 'prize_places' then
    begin
      v_prize_places := (p_updates->>'prize_places')::int;
    exception when others then
      v_prize_places := null;
    end;
    if v_prize_places is null or v_prize_places not in (3, 5) then
      return jsonb_build_object(
        'ok', false,
        'error', 'invalid_input',
        'message', 'Prize places must be 3 or 5.'
      );
    end if;
  end if;

  update public.organizations
  set
    name = case when p_updates ? 'name' then coalesce(nullif(btrim(p_updates->>'name'), ''), name) else name end,
    email = case when p_updates ? 'email' then nullif(btrim(p_updates->>'email'), '') else email end,
    tie_breaker_enabled = case when p_updates ? 'tie_breaker_enabled' then coalesce((p_updates->>'tie_breaker_enabled')::boolean, tie_breaker_enabled) else tie_breaker_enabled end,
    tie_breaker_method = case when p_updates ? 'tie_breaker_method' then coalesce(p_updates->>'tie_breaker_method', tie_breaker_method) else tie_breaker_method end,
    tie_management_enabled = case when p_updates ? 'tie_management_enabled' then coalesce((p_updates->>'tie_management_enabled')::boolean, tie_management_enabled) else tie_management_enabled end,
    tie_rule = case when p_updates ? 'tie_rule' then v_tie_rule else tie_rule end,
    prize_places = case when p_updates ? 'prize_places' then v_prize_places else prize_places end,
    custom_participant_fields = case when p_updates ? 'custom_participant_fields' then coalesce(p_updates->'custom_participant_fields', custom_participant_fields) else custom_participant_fields end,
    blind_judging_enabled = case when p_updates ? 'blind_judging_enabled' then coalesce((p_updates->>'blind_judging_enabled')::boolean, blind_judging_enabled) else blind_judging_enabled end,
    auto_advance_enabled = case when p_updates ? 'auto_advance_enabled' then coalesce((p_updates->>'auto_advance_enabled')::boolean, auto_advance_enabled) else auto_advance_enabled end,
    grace_period_enabled = case when p_updates ? 'grace_period_enabled' then coalesce((p_updates->>'grace_period_enabled')::boolean, grace_period_enabled) else grace_period_enabled end,
    isolated_jury_enabled = case when p_updates ? 'isolated_jury_enabled' then coalesce((p_updates->>'isolated_jury_enabled')::boolean, isolated_jury_enabled) else isolated_jury_enabled end,
    projector_blind_mode = case when p_updates ? 'projector_blind_mode' then coalesce((p_updates->>'projector_blind_mode')::boolean, projector_blind_mode) else projector_blind_mode end,
    projector_spotlight_mode = case when p_updates ? 'projector_spotlight_mode' then coalesce((p_updates->>'projector_spotlight_mode')::boolean, projector_spotlight_mode) else projector_spotlight_mode end,
    projector_ticker_text = case when p_updates ? 'projector_ticker_text' then coalesce(v_clean_ticker, '') else projector_ticker_text end,
    projector_carousel_interval = case when p_updates ? 'projector_carousel_interval' then v_interval else projector_carousel_interval end,
    projector_confetti_at = case when p_updates ? 'projector_confetti_at' then nullif(p_updates->>'projector_confetti_at', '')::timestamptz else projector_confetti_at end
  where upper(org_id) = upper(v_org_id)
  returning * into v_row;

  if v_row.id is null then
    return jsonb_build_object('ok', false, 'error', 'not_found', 'message', 'Organization not found.');
  end if;

  return jsonb_build_object('ok', true, 'data', to_jsonb(v_row) - 'password');
end;
$$;

revoke all on function public.org_update(text, text, jsonb) from public;
grant execute on function public.org_update(text, text, jsonb) to anon, authenticated;

-- 3. Server-authoritative End Event blocker check helper
create or replace function public._fj_check_event_end_blockers(
  p_event_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_event public.events;
  v_prize_places int := 3;
  v_blockers jsonb := '[]'::jsonb;
  v_has_prize_tie boolean := false;
  v_has_pending_absence boolean := false;
  v_has_active_or_stale_round boolean := false;
  v_has_missing_marks boolean := false;
begin
  select *
  into v_event
  from public.events
  where id = p_event_id;

  if v_event.id is null then
    return v_blockers;
  end if;

  select case when coalesce(o.prize_places, 3) = 5 then 5 else 3 end
  into v_prize_places
  from public.organizations o
  where upper(o.org_id) = upper(v_event.org_id)
  limit 1;

  v_prize_places := coalesce(v_prize_places, 3);

  -- 1. Unresolved tie touching a prize place (ties strictly below prize_places are allowed)
  select exists (
    select 1
    from public._fj_detect_event_tie_groups(p_event_id) g
    where g.tied_rank <= v_prize_places
      and not exists (
        select 1
        from public.tie_rounds r
        where r.event_id = p_event_id
          and r.group_key = g.group_key
          and r.status = 'published'
          and r.is_stale = false
          and coalesce(r.score_fingerprint, '') = coalesce(g.score_fingerprint, '')
      )
  ) into v_has_prize_tie;

  if v_has_prize_tie then
    v_blockers := v_blockers || to_jsonb(
      case
        when v_prize_places = 5 then 'Tie in the top 5 places. Resolve it first.'
        else 'Tie in the top 3 places. Resolve it first.'
      end
    );
  end if;

  -- 2. Pending absence request
  select exists (
    select 1
    from public.participant_absences pa
    where pa.event_id = p_event_id
      and pa.status = 'pending'
  ) into v_has_pending_absence;

  if v_has_pending_absence then
    v_blockers := v_blockers || to_jsonb('An absence request is pending'::text);
  end if;

  -- 3. Tie round is open, closed (not published), or stale
  select (
    exists (
      select 1
      from public.tie_rounds r
      where r.event_id = p_event_id
        and (
          r.status in ('open', 'closed')
          or (r.is_stale = true and r.status <> 'cancelled_stale')
        )
    )
    or exists (
      select 1
      from public._fj_find_stale_tie_rounds(p_event_id)
    )
  ) into v_has_active_or_stale_round;

  if v_has_active_or_stale_round then
    v_blockers := v_blockers || to_jsonb('A tie round is open, closed, or stale'::text);
  end if;

  -- 4. Active participant missing marks from any assigned judge and not confirmed Absent
  --    (real zero counts as a score; confirmed Absent is excluded; Not Ready is ignored)
  with active_judges as (
    select j.id
    from public.judges j
    where upper(j.org_id) = upper(v_event.org_id)
      and coalesce(j.is_active, true) = true
      and (
        cardinality(coalesce(v_event.assigned_judges, '{}'::text[])) = 0
        or j.id::text = any(coalesce(v_event.assigned_judges, '{}'::text[]))
        or v_event.id::text = any(coalesce(j.assigned_events, '{}'::text[]))
      )
  ),
  active_participants as (
    select p.id
    from public.participants p
    where upper(p.org_id) = upper(v_event.org_id)
      and coalesce(p.is_active, true) = true
      and (
        cardinality(coalesce(v_event.assigned_participants, '{}'::text[])) = 0
        or p.id::text = any(coalesce(v_event.assigned_participants, '{}'::text[]))
      )
      and not exists (
        select 1
        from public.participant_absences pa
        where pa.event_id = p_event_id
          and pa.participant_id = p.id
          and pa.status = 'confirmed'
      )
  ),
  latest_scores as (
    select distinct on (s.participant_id, s.judge_id)
      s.participant_id,
      s.judge_id,
      s.total_score,
      coalesce((s.score_payload->>'is_absent')::boolean, false) as is_absent_marker
    from public.scores s
    where s.event_id = p_event_id
    order by s.participant_id, s.judge_id, s.created_at desc, s.id desc
  )
  select exists (
    select 1
    from active_participants ap
    cross join active_judges aj
    where not exists (
      select 1
      from latest_scores ls
      where ls.participant_id = ap.id
        and ls.judge_id = aj.id
        and ls.total_score is not null
        and ls.is_absent_marker = false
    )
  ) into v_has_missing_marks;

  if v_has_missing_marks then
    v_blockers := v_blockers || to_jsonb('Some participants are missing marks or confirmed absence'::text);
  end if;

  return v_blockers;
end;
$$;

revoke all on function public._fj_check_event_end_blockers(uuid) from public, anon, authenticated;

-- PART A VERIFICATION (read-only, returns ONE jsonb cell)
select jsonb_build_object(
  'part', 'verify_17_8_2_part_a',
  'prize_places_column_exists', exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'organizations'
      and column_name = 'prize_places'
  ),
  'prize_places_default_3', coalesce((
    select column_default ~ '3'
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'organizations'
      and column_name = 'prize_places'
  ), false),
  'prize_places_check_constraint', exists (
    select 1
    from pg_constraint
    where conrelid = to_regclass('public.organizations')
      and conname = 'chk_organizations_prize_places'
  ),
  'invalid_prize_places_rows', (
    select count(*)::int
    from public.organizations
    where prize_places is null or prize_places not in (3, 5)
  ),
  'org_update_supports_prize_places', position(
    'prize_places' in coalesce(pg_get_functiondef(to_regprocedure('public.org_update(text, text, jsonb)')), '')
  ) > 0,
  'org_update_verification_status_absent', position(
    'verification_status' in coalesce(pg_get_functiondef(to_regprocedure('public.org_update(text, text, jsonb)')), '')
  ) = 0,
  'blocker_fn_exists', (
    to_regprocedure('public._fj_check_event_end_blockers(uuid)') is not null
  ),
  'blocker_fn_not_public', (
    not has_function_privilege('anon', 'public._fj_check_event_end_blockers(uuid)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public._fj_check_event_end_blockers(uuid)', 'EXECUTE')
  )
) as verify_17_8_2_part_a;
