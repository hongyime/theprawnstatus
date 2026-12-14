-- Forward fix for 20261214010000: a COMMIT-containing procedure cannot run
-- inside pg_cron or the Management API transaction ("invalid transaction
-- termination", verified against production 2026-12-14). Replace it with a
-- single-transaction chunked function: chunks bound per-statement work,
-- the whole prune plus its log row commit atomically, and the same code
-- path runs under pg_cron, psql, and the Management API.
notify pgrst, 'reload schema';

drop procedure if exists public.prune_status_data(integer, integer, boolean);

create function public.prune_status_data(
  p_retention_days integer default 400,
  p_chunk integer default 1000,
  p_dry_run boolean default true
)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  v_cutoff timestamptz := now() - (p_retention_days || ' days')::interval;
  v_date_cutoff date := (now() - (p_retention_days || ' days')::interval)::date;
  v_deleted bigint;
  v_batches bigint := 0;
  v_samples bigint := 0;
  v_health_runs bigint := 0;
  v_health_history bigint := 0;
begin
  if p_retention_days < 180 then
    raise exception 'retention % days is below the 180-day safety floor', p_retention_days;
  end if;
  if p_chunk < 1 or p_chunk > 10000 then
    raise exception 'chunk size % out of range 1..10000', p_chunk;
  end if;

  if p_dry_run then
    select count(*) into v_batches from public.status_probe_batches where first_checked_at < v_cutoff;
    select count(*) into v_samples from public.status_samples where checked_at < v_cutoff;
    select count(*) into v_health_runs from public.health_runs where generated_at < v_cutoff;
    select count(*) into v_health_history from public.health_history where d < v_date_cutoff;
  else
    loop
      delete from public.status_probe_batches b
      where (b.runner, b.slot) in (
        select runner, slot from public.status_probe_batches
        where first_checked_at < v_cutoff limit p_chunk
      );
      get diagnostics v_deleted = row_count;
      v_batches := v_batches + v_deleted;
      exit when v_deleted = 0;
    end loop;

    loop
      delete from public.status_samples s
      where (s.runner, s.checked_at, s.target_id) in (
        select runner, checked_at, target_id from public.status_samples
        where checked_at < v_cutoff limit p_chunk
      );
      get diagnostics v_deleted = row_count;
      v_samples := v_samples + v_deleted;
      exit when v_deleted = 0;
    end loop;

    loop
      delete from public.health_runs h
      where h.id in (
        select id from public.health_runs where generated_at < v_cutoff limit p_chunk
      );
      get diagnostics v_deleted = row_count;
      v_health_runs := v_health_runs + v_deleted;
      exit when v_deleted = 0;
    end loop;

    loop
      delete from public.health_history h
      where h.d in (
        select d from public.health_history where d < v_date_cutoff limit p_chunk
      );
      get diagnostics v_deleted = row_count;
      v_health_history := v_health_history + v_deleted;
      exit when v_deleted = 0;
    end loop;
  end if;

  insert into public.status_prune_log
    (retention_days, dry_run, batches_deleted, samples_deleted, health_runs_deleted, health_history_deleted)
  values
    (p_retention_days, p_dry_run, v_batches, v_samples, v_health_runs, v_health_history);

  return jsonb_build_object(
    'retention_days', p_retention_days,
    'dry_run', p_dry_run,
    'batches_deleted', v_batches,
    'samples_deleted', v_samples,
    'health_runs_deleted', v_health_runs,
    'health_history_deleted', v_health_history
  );
end;
$$;
revoke all on function public.prune_status_data(integer, integer, boolean) from public, anon, authenticated;
grant execute on function public.prune_status_data(integer, integer, boolean) to service_role;
