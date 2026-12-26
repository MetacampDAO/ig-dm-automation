-- Harden SECURITY DEFINER functions originally defined in 0001 and 0002.
-- Empty search_path plus schema-qualified names block search_path hijacking.
-- EXECUTE stays limited to service_role; PUBLIC, anon, and authenticated cannot call these RPCs.
-- set_campaign_review and set_campaign_status were replaced in 0005; this migration hardens the live signatures.

create or replace function public.claim_webhook_event(p_id uuid)
returns setof public.webhook_events
language sql
security definer
set search_path = ''
as $$
  update public.webhook_events set process_lease_until = now() + interval '60 seconds'
  where id = p_id and processed_at is null and process_attempts < 3
    and (process_lease_until is null or process_lease_until < now())
  returning *;
$$;
revoke execute on function public.claim_webhook_event(uuid) from public, anon, authenticated;
grant execute on function public.claim_webhook_event(uuid) to service_role;

create or replace function public.finish_webhook_event(p_id uuid, p_error text default null)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.webhook_events set
    processed_at = case when p_error is null then now() else null end,
    process_error = p_error,
    process_attempts = process_attempts + 1,
    process_lease_until = null
  where id = p_id;
$$;
revoke execute on function public.finish_webhook_event(uuid, text) from public, anon, authenticated;
grant execute on function public.finish_webhook_event(uuid, text) to service_role;

create or replace function public.claim_outbound(p_id uuid, p_owner text)
returns setof public.outbound_actions
language sql
security definer
set search_path = ''
as $$
  update public.outbound_actions
  set state = 'sending', lease_until = now() + interval '60 seconds', owner = p_owner, attempts = attempts + 1
  where id = p_id and due_at <= now()
    and (state = 'queued' or (state = 'sending' and lease_until < now()))
  returning *;
$$;
revoke execute on function public.claim_outbound(uuid, text) from public, anon, authenticated;
grant execute on function public.claim_outbound(uuid, text) to service_role;

create or replace function public.advance_conversation(p_id uuid, p_stage text, p_patch jsonb default '{}')
returns setof public.conversations
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.conversations;
  v_rank_old int;
  v_rank_new int;
begin
  select * into v_old from public.conversations where id = p_id for update;
  if not found then return; end if;
  v_rank_old := array_position(array['opened','awaiting_interaction','interaction_received','follow_prompted','delivered','closed'], v_old.stage);
  v_rank_new := array_position(array['opened','awaiting_interaction','interaction_received','follow_prompted','delivered','closed'], p_stage);
  if v_rank_new is null or v_rank_new < v_rank_old then raise exception 'invalid stage transition'; end if;
  return query update public.conversations set stage = p_stage,
    igsid = coalesce(p_patch->>'igsid', igsid),
    last_inbound_at = coalesce((p_patch->>'last_inbound_at')::timestamptz, last_inbound_at),
    consent_event_type = coalesce(p_patch->>'consent_event_type', consent_event_type),
    private_reply_sent_at = coalesce((p_patch->>'private_reply_sent_at')::timestamptz, private_reply_sent_at),
    follow_state = coalesce(p_patch->>'follow_state', follow_state),
    follow_checked_at = coalesce((p_patch->>'follow_checked_at')::timestamptz, follow_checked_at),
    fulfilled_at = coalesce((p_patch->>'fulfilled_at')::timestamptz, fulfilled_at),
    paused = coalesce((p_patch->>'paused')::boolean, paused),
    needs_human = coalesce((p_patch->>'needs_human')::boolean, needs_human),
    opted_out = coalesce((p_patch->>'opted_out')::boolean, opted_out),
    updated_at = now() where id = p_id returning *;
end; $$;
revoke execute on function public.advance_conversation(uuid, text, jsonb) from public, anon, authenticated;
grant execute on function public.advance_conversation(uuid, text, jsonb) to service_role;

create or replace function public.delete_igsid(p_account_ig_user_id text, p_igsid text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.follow_rechecks where conversation_id in
    (select c.id from public.conversations c join public.campaigns cp on cp.id = c.campaign_id join public.accounts a on a.id = cp.account_id where a.ig_user_id = p_account_ig_user_id and (c.igsid = p_igsid or c.comment_id in (select payload->>'id' from public.webhook_events where account_ig_user_id = p_account_ig_user_id and payload #>> '{from,id}' = p_igsid)));
  delete from public.outbound_actions where conversation_id in
    (select c.id from public.conversations c join public.campaigns cp on cp.id = c.campaign_id join public.accounts a on a.id = cp.account_id where a.ig_user_id = p_account_ig_user_id and (c.igsid = p_igsid or c.comment_id in (select payload->>'id' from public.webhook_events where account_ig_user_id = p_account_ig_user_id and payload #>> '{from,id}' = p_igsid)));
  delete from public.conversations where id in
    (select c.id from public.conversations c join public.campaigns cp on cp.id = c.campaign_id join public.accounts a on a.id = cp.account_id where a.ig_user_id = p_account_ig_user_id and (c.igsid = p_igsid or c.comment_id in (select payload->>'id' from public.webhook_events where account_ig_user_id = p_account_ig_user_id and payload #>> '{from,id}' = p_igsid)));
  delete from public.unmatched_inbound where account_ig_user_id = p_account_ig_user_id and igsid = p_igsid;
  -- Keep only the one-way STOP suppression digest; no raw IGSID is present in that table.
  delete from public.webhook_events where account_ig_user_id = p_account_ig_user_id and
    (payload #>> '{sender,id}' = p_igsid or payload #>> '{recipient,id}' = p_igsid or payload #>> '{from,id}' = p_igsid);
  delete from public.audit_log where target = p_igsid or detail->>'from_comment' = p_igsid or detail->>'from_reply' = p_igsid;
  delete from public.raw_webhook_debug;
end; $$;
revoke execute on function public.delete_igsid(text, text) from public, anon, authenticated;
grant execute on function public.delete_igsid(text, text) to service_role;

-- Live signatures from 0005 (the 0001 overloads were dropped).
create or replace function public.set_campaign_review(p_id uuid, p_field text, p_value boolean, p_actor text, p_expected_revision integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.campaigns;
  v_copy boolean;
  v_links boolean;
begin
  select * into v_old from public.campaigns where id = p_id for update;
  if not found then raise exception 'campaign not found'; end if;
  if v_old.revision is distinct from p_expected_revision then raise exception 'campaign changed since you loaded it'; end if;
  if v_old.status not in ('draft','paused') then raise exception 'campaign cannot be reviewed in this status'; end if;
  if p_field not in ('copy_approved','links_verified') then raise exception 'invalid review field'; end if;
  v_copy := case when p_field = 'copy_approved' then p_value else v_old.copy_approved end;
  v_links := case when p_field = 'links_verified' then p_value else v_old.links_verified end;
  update public.campaigns set copy_approved = v_copy, links_verified = v_links,
    comparison_checked_at = case when p_field = 'copy_approved' and p_value then now() when not v_copy then null else comparison_checked_at end,
    approved_revision = case when v_copy and v_links then revision else null end, updated_at = now() where id = p_id;
  insert into public.audit_log(actor, action, target, detail) values (p_actor, p_field, p_id::text, jsonb_build_object('value', p_value));
end; $$;
revoke execute on function public.set_campaign_review(uuid, text, boolean, text, integer) from public, anon, authenticated;
grant execute on function public.set_campaign_review(uuid, text, boolean, text, integer) to service_role;

create or replace function public.set_campaign_status(p_id uuid, p_status text, p_actor text, p_expected_revision integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare v_old public.campaigns;
begin
  select * into v_old from public.campaigns where id = p_id for update;
  if not found then raise exception 'campaign not found'; end if;
  if v_old.revision is distinct from p_expected_revision then raise exception 'campaign changed since you loaded it'; end if;
  if not ((v_old.status in ('draft','paused') and p_status = 'active') or
          (v_old.status = 'active' and p_status = 'paused') or
          (v_old.status in ('draft','paused') and p_status = 'archived')) then
    raise exception 'invalid campaign status transition';
  end if;
  if p_status = 'active' and (not v_old.copy_approved or not v_old.links_verified or
      v_old.approved_revision is distinct from v_old.revision or v_old.comparison_checked_at is null or v_old.media_id is null) then
    raise exception 'campaign review or media ID missing';
  end if;
  update public.campaigns set status = p_status, updated_at = now() where id = p_id;
  insert into public.audit_log(actor, action, target, detail) values (p_actor, 'campaign_' || p_status, p_id::text, jsonb_build_object('from', v_old.status));
end; $$;
revoke execute on function public.set_campaign_status(uuid, text, text, integer) from public, anon, authenticated;
grant execute on function public.set_campaign_status(uuid, text, text, integer) to service_role;

create or replace function public.configure_job_runner(p_app_url text, p_job_secret text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare v_url text;
begin
  if p_app_url !~ '^https://[A-Za-z0-9.-]+/?$' then raise exception 'HTTPS app origin required'; end if;
  if length(p_job_secret) < 32 then raise exception 'JOB_SECRET too short'; end if;
  v_url := rtrim(p_app_url, '/') || '/api/jobs/run';
  perform cron.unschedule('ig-dm-jobs') where exists (select 1 from cron.job where jobname = 'ig-dm-jobs');
  perform cron.schedule('ig-dm-jobs', '* * * * *', format(
    'select net.http_post(url := %L, headers := jsonb_build_object(''x-job-secret'', %L, ''Content-Type'', ''application/json''), body := ''{}''::jsonb);',
    v_url, p_job_secret));
end; $$;
revoke execute on function public.configure_job_runner(text, text) from public, anon, authenticated;
grant execute on function public.configure_job_runner(text, text) to service_role;
