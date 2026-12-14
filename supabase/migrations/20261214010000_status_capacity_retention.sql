-- Storage robustness (SPEC-storage-robustness.md, owner decisions 2026-12-13):
-- capacity reporting for the weekly alert workflow, and chunked retention
-- pruning at 400 days (5-minute cadence retained, no archive step).
-- The capacity guard keeps measuring pg_database_size; regular autovacuum
-- reclaims dead tuple space for reuse after prunes, keeping the database
-- file near its live size. VACUUM FULL remains a manual option, never
-- automatic, because it locks the pruned tables.
notify pgrst, 'reload schema';

create function public.status_capacity_report()
returns jsonb language sql stable security invoker set search_path = '' as $$
  with lease as (
    select enabled, capacity_limit_bytes, committed_slot
    from public.status_collector_leases
    where runner = 'github-actions'
  ), batch_agg as (
    select count(*)::numeric as total_batches,
           pg_total_relation_size('public.status_probe_batches')::numeric as batches_bytes
    from public.status_probe_batches
  ), recent as (
    select count(*)::numeric as batches_30d
    from public.status_probe_batches
    where created_at >= now() - interval '30 days'
  ), agg as (
    select
      pg_database_size(current_database())::numeric as db_bytes,
      (select capacity_limit_bytes::numeric from lease) as cap_bytes,
      (select enabled from lease) as lease_enabled,
      (select committed_slot from lease) as committed_slot,
      (select total_batches from batch_agg) as batches_total,
      (select batches_30d from recent) as batches_30d,
      (select max(created_at) from public.status_probe_batches) as last_batch_at,
      (select max(generated_at) from public.health_runs) as last_health_at
  ), growth as (
    select
      case
        when batches_total > 0 and batches_30d > 0 then
          (batches_bytes / batches_total) * (batches_30d / 30.0)
        else null
      end as bytes_per_day
    from agg, batch_agg
  )
  select jsonb_build_object(
    'db_bytes', (select db_bytes from agg),
    'cap_bytes', (select cap_bytes from agg),
    'pct_of_cap', round(100.0 * (select db_bytes from agg) / nullif((select cap_bytes from agg), 0), 2),
    'lease_enabled', coalesce((select lease_enabled from agg), false),
    'committed_slot', (select committed_slot from agg),
    'last_batch_at', (select last_batch_at from agg),
    'last_health_at', (select last_health_at from agg),
    'batches_total', (select batches_total from agg),
    'batches_30d', (select batches_30d from agg),
    'est_bytes_per_day', (select round(bytes_per_day) from growth),
    'projected_days_to_cap', case
      when (select bytes_per_day from growth) is null then null
      else floor(((select cap_bytes from agg) - (select db_bytes from agg)) / (select bytes_per_day from growth))::bigint
    end
  );
$$;
revoke all on function public.status_capacity_report() from public, anon, authenticated;
grant execute on function public.status_capacity_report() to service_role;

create table public.status_prune_log (
  id bigint generated always as identity primary key,
  ran_at timestamptz not null default now(),
  retention_days integer not null,
  dry_run boolean not null,
  batches_deleted bigint not null default 0,
  samples_deleted bigint not null default 0,
  health_runs_deleted bigint not null default 0,
  health_history_deleted bigint not null default 0
);
alter table public.status_prune_log enable row level security;
revoke all on public.status_prune_log from public, anon, authenticated;
grant select, insert on public.status_prune_log to service_role;
grant usage, select on sequence public.status_prune_log_id_seq to service_role;

create procedure public.prune_status_data(
  p_retention_days integer default 400,
  p_chunk integer default 1000,
  p_dry_run boolean default true
)
language plpgsql security invoker set search_path = '' as $$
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
    insert into public.status_prune_log
      (retention_days, dry_run, batches_deleted, samples_deleted, health_runs_deleted, health_history_deleted)
    values
      (p_retention_days, true, v_batches, v_samples, v_health_runs, v_health_history);
    return;
  end if;

  loop
    delete from public.status_probe_batches b
    where (b.runner, b.slot) in (
      select runner, slot from public.status_probe_batches
      where first_checked_at < v_cutoff limit p_chunk
    );
    get diagnostics v_deleted = row_count;
    v_batches := v_batches + v_deleted;
    commit;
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
    commit;
    exit when v_deleted = 0;
  end loop;

  loop
    delete from public.health_runs h
    where h.id in (
      select id from public.health_runs where generated_at < v_cutoff limit p_chunk
    );
    get diagnostics v_deleted = row_count;
    v_health_runs := v_health_runs + v_deleted;
    commit;
    exit when v_deleted = 0;
  end loop;

  loop
    delete from public.health_history h
    where h.d in (
      select d from public.health_history where d < v_date_cutoff limit p_chunk
    );
    get diagnostics v_deleted = row_count;
    v_health_history := v_health_history + v_deleted;
    commit;
    exit when v_deleted = 0;
  end loop;

  insert into public.status_prune_log
    (retention_days, dry_run, batches_deleted, samples_deleted, health_runs_deleted, health_history_deleted)
  values
    (p_retention_days, false, v_batches, v_samples, v_health_runs, v_health_history);
end;
$$;
revoke all on procedure public.prune_status_data(integer, integer, boolean) from public, anon, authenticated;
grant execute on procedure public.prune_status_data(integer, integer, boolean) to service_role;
