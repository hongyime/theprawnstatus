# Spec: Storage robustness — staying under the free-tier database quota forever

Date: 2026-12-13 · Author: Sisyphus (agent) · Status: **APPROVED & IMPLEMENTED 2026-12-14** — owner decisions: (1) prune at 400 days, destruction accepted, no archive; (2) stay at 5-minute cadence and prune; (3) GitHub issue + failing job alert approved. Options 2 and 1 implemented (migrations `20261214010000` + forward fix `20261214020000`, weekly `capacity-check` workflow, monthly `status-retention-monthly` cron active). Options 3 (cadence) and 4 (archive) dropped by owner decision. One deviation from this draft, forced by production evidence: pruning is a single-transaction chunked *function*, not a COMMIT-ing procedure — procedures with COMMIT fail under pg_cron/Management-API transactions ("invalid transaction termination", hit and fixed 2026-12-14).

## Problem

The status board stores every probe sample forever in Supabase Postgres. The collector
already protects itself: at 400 MB (`capacity_limit_bytes` on the lease) the claim and
both cron jobs refuse collection and disable themselves — gracefully, history stays
readable. But 400 MB is a cliff, not a solution:

- Supabase's free database-size quota is **500 MB, evaluated per organization summing
  all projects** (you have 12), on **average daily size** — overshoot lingers in the
  billing-period average even after shrinking, and crossing it triggers fair-use
  restrictions (HTTP 402) that break the collector and API ungracefully.
- Today the project DB is 27.5 MB. Worst-case growth by the repo's own fixtures
  (`SCHEDULER.md`: 90 days of batches ≈ 22 MB) is ~90 MB/year → the 400 MB cliff in
  roughly 4 years, sooner if other projects in the org grow.
- When the cliff trips, the only signal is a stale board — if nobody looks, nobody knows.

Owner constraint for everything below: **free tier only. No paid plans.**

## Goal

The board runs indefinitely on the free quota: database size plateaus well under
400 MB, the approach to the cap is announced weeks ahead, and no probe data inside
the dashboard's 90-day window is ever lost.

## Non-Goals

- No paid Supabase/Vercel tier (owner constraint).
- No raising `capacity_limit_bytes` above 400 MB (see Rejected).
- No change to what the dashboard displays, probe targets, or health checks.
- No deletion of the current projection, lease, or target configuration, ever.

## Grounding facts (verified in code/production, 2026-12-13)

| Fact | Evidence |
|---|---|
| Cap guard measures `pg_database_size(current_database())` | `claim_status_collection` (migration `20260913100307`, line 132), both jobs in `supabase/operations/status-cron.sql` |
| Cap max is hardcoded: check constraint `between 1000000 and 400000000` | migration `20260913100307`, line 16 |
| Slot interval hardcoded `date_bin(interval '5 minutes', …)` | same migration, line 136 |
| UI stale threshold `STALE_MINUTES = 20` | `src/hooks/useStatusData.ts:13`; health stale = 48h in `useHealthData.ts` |
| Display window is 90 days | `WINDOW_DAYS = 90` in `scripts/lib/summary.ts:11` |
| Readers union legacy samples + batches for a window | `status_raw_window()` RPC (service_role only) |
| Health tables: `health_runs` (full report per run), `health_history` (per-day scores) | migration `20260811000000` |
| Live sizes: DB 27.5 MB; `status_runs_legacy` 8.2 MB + `status_samples` 5.5 MB (frozen); `status_probe_batches` 0.2 MB; `health_runs` 0.3 MB | production `pg_stat_user_tables`, 2026-12-13 |

**Critical consequence:** the guard measures the database *file* size. `DELETE` alone
does not shrink it — pruned space is reused but `pg_database_size` stays. Any pruning
design must pair deletes with `VACUUM FULL` on the pruned tables (brief lock, seconds
at these sizes) or the cap will trip on phantom bytes.

## Options

### Option 1 — Retention pruning (the actual fix)

Delete probe/health rows older than a retention period `R`, chunked and logged.
Recommended `R = 400 days` (≫ the 90-day display window, keeps >1 year of evidence).

- **What:** SQL function `prune_status_data(p_days int, p_chunk int)` deleting in
  ≤1,000-row transactions: `status_probe_batches` (`first_checked_at < now()-R`),
  `status_samples` (`checked_at < now()-R`), `health_runs` (`generated_at < now()-R`),
  `health_history` (`d < current_date-R`). Followed by `VACUUM FULL` on
  `status_probe_batches` and `status_samples` in the same maintenance run.
  Legacy `status_runs_legacy` rows older than `R` are pruned only in phase 2 (below)
  once archive option 4 exists — the view/`status_raw_window` union makes legacy
  and batch data interchangeable for readers, so partial pruning is safe.
- **Where:** new migration `supabase/migrations/<ts>_status_retention.sql`
  (function + `status_prune_log` table: run time, table, rows deleted, dry-run flag);
  monthly pg_cron job `status-retention-monthly` calling it (inactive until enabled,
  per `status-cron.sql` pattern); `SCHEDULER.md` updated.
- **Guardrails:** refuses `R < 180` (protects the 90-day window + rebuild margin);
  dry-run mode returns counts only; every run logged; never touches
  `status_current`, `status_collector_leases`, `status_target_configs`.
- **Effect:** growth becomes flat. At 5-min cadence steady state ≈ 400 days ×
  ~0.25 MB/day ≈ 100 MB of batches worst-case, less in practice.
- **Cost/effort:** ~1–2 days including SQL fixtures. Free tier: unaffected.

### Option 2 — Alert before the cap (do this first, it's cheap)

- **What:** SQL function `status_capacity_report()` (service_role only) returning
  `db_bytes`, `cap_bytes`, `pct_of_cap`, `lease_enabled`, `last_batch_at`,
  and `days_to_cap` projected from batch bytes written in the last 30 days.
  GitHub workflow `capacity-check.yml` runs weekly: calls the RPC via PostgREST
  with the existing `SUPABASE_SECRET_KEY` secret, then:
  - ≥70% of cap (280 MB): create/update one tracking GitHub issue (fixed title,
    searched before creating — no spam).
  - ≥87.5% (350 MB): fail the job (`::warning::` + exit 1) so Actions surfaces it.
- **Where:** migration adding the function; `.github/workflows/capacity-check.yml`.
  No new secrets, no paid services, no webhook keys to manage.
- **Effect:** the cliff becomes a scheduled, visible decision point.
- **Cost/effort:** ~half a day.

### Option 3 — Reduce inflow: 10-minute probes (halves growth)

- **What:** change cadence 5 → 10 minutes everywhere it is encoded:
  1. `cron.schedule` for `status-uptime-5m` → `*/10 * * * *` (rename job to
     `status-uptime-10m` in the same migration; keep the paired rebuild job name).
  2. `date_bin(interval '5 minutes', …)` → `'10 minutes'` in
     `claim_status_collection` (new forward migration; slots stay aligned,
     commit idempotence `(runner, slot)` unchanged).
  3. `STALE_MINUTES` 20 → 30 in `src/hooks/useStatusData.ts` (2× cadence + buffer;
     15-min cadence would be 45). Copy in `src/App.tsx`/README ("every 5 min") updated.
  4. Batch check `last-first ≤ 120s` and 145s lease unchanged (probes still ~seconds).
- **Tradeoff:** outage detection latency doubles (worst case ~10 min to first red
  slot). At 15-min cadence growth drops to ~30 MB/yr but detection latency triples.
  **Recommendation if adopted: 10 minutes.**
- **Effect:** worst-case growth ~90 → ~45 MB/year; combined with Option 1, plateau halves.
- **Cost/effort:** ~half a day including tests. Free tier: unaffected.

### Option 4 — Archive cold data to compressed object storage, then prune

Phase 2 of Option 1 for owners who want the evidence kept (the current design
preserves every sample; this preserves it *outside* the quota-counted database).

- **What:** private Supabase Storage bucket `status-archive`. New script
  `scripts/archive-status-data.ts` (monthly GitHub workflow, manual dispatch first):
  pages one month of `status_probe_batches` + `status_samples` via PostgREST
  (service key), writes `batches/YYYY-MM.jsonl.gz` (node `zlib`), uploads via the
  Storage API, records `status_archive_manifest(month, object_path, sha256, rows,
  bytes, created_at)` (new table, migration), then re-downloads and verifies the
  hash before marking the month archived.
- **Invariant coupling:** Option 1's prune refuses any month `< R` that is not
  either (a) past retention with archiving disabled (owner's explicit choice), or
  (b) present in the manifest as verified. Archive-before-prune is enforced in SQL.
- **Free-tier fit:** raw growth ~90 MB/year compresses to roughly 10–20 MB/year
  (verify current Storage free quota at implementation; even 10× that fits for decades).
- **Cost/effort:** ~2–3 days. Defer until Option 1 is approved and size approaches ~250 MB.

### Rejected

- **Raise cap toward 500 MB:** needs a migration (check constraint), buys ~1 year,
  and moves the failure mode *into* the org-quota 402 zone, where the average-daily
  metric punishes overshoot for the rest of the billing period.
- **Paid plan:** owner constraint (free only). Would remove the problem financially.
- **Downsampling old data into hourly aggregates in-DB:** more code than pruning,
  destroys the raw evidence the daily rebuild depends on. Archive (Option 4) dominates it.

## Recommended sequence (trigger-based, not date-based)

| Phase | Option | Trigger | Why then |
|---|---|---|---|
| 0 | 2 — Alert | Owner approval, any time (do first) | Half a day; converts silent cliff into a decision |
| 1 | 3 — 10-min cadence | At ~150 MB, or immediately if preferred | Halves growth for near-zero risk |
| 2 | 1 — Pruning (R=400d) | At ~250 MB or ~12 months before projected cap | Makes size flat; destructive, needs explicit sign-off |
| 3 | 4 — Archive + prune archived | Before first destructive prune, if evidence must be kept | Preservation path for Option 1 |

Until then: no action required. At 27.5 MB there are years of headroom.

## Invariants (testable)

- V1: No row inside the 90-day display window is ever deleted (`status_raw_window`
  results for the last 90 days are byte-identical before/after any prune — parity query).
- V2: `status_current`, lease, and target-config rows are never pruned.
- V3: Pruning is chunked (≤1,000 rows/txn), resumable, and logged in `status_prune_log`.
- V4: If archiving is enabled, a month is pruned only with a verified manifest entry.
- V5: The capacity guard keeps measuring `pg_database_size` (matches the billing metric);
  prunes are followed by `VACUUM FULL` so the guard sees reclaimed space.
- V6: Cadence, slot interval, and `STALE_MINUTES` always agree (2×cadence + 10m buffer).

## Tasks (when approved — per option, files named)

- T2.1 `status_capacity_report()` + grants — `supabase/migrations/<ts>_status_capacity.sql`
- T2.2 Weekly workflow — `.github/workflows/capacity-check.yml`
- T3.1 Cadence migration (cron rename/schedule, `date_bin`) — `supabase/migrations/<ts>_status_cadence_10m.sql`, `supabase/operations/status-cron.sql`
- T3.2 UI threshold + copy — `src/hooks/useStatusData.ts`, `src/App.tsx`, `README.md`, `SCHEDULER.md`
- T1.1 Prune function + log table + monthly cron (inactive) — `supabase/migrations/<ts>_status_retention.sql`
- T1.2 SQL fixture tests (window parity, chunking, guardrails) — `tests/collector/` per `SCHEDULER.md`
- T4.1 Archive script + manifest table + monthly workflow — `scripts/archive-status-data.ts`, `.github/workflows/archive-status-data.yml`, migration

## Verification

| Check | How |
|---|---|
| Unit tests | `npm test` (109 existing must stay green; new tests for stale threshold + capacity report parsing) |
| SQL contracts | Existing isolated fixtures in `tests/collector/` (per `SCHEDULER.md` release order) extended for prune/capacity functions |
| Window parity (V1) | Fingerprint `status_raw_window(last 90d)` + `status_current` summary before/after a dry-run + real prune on the fixture DB |
| Manual (prod, read-only first) | Dry-run counts from `status_capacity_report()` reviewed before any enable; after enable, watch two consecutive cron slots commit (lease `committed_slot` advances) and the live board stay fresh |
| Browser | Playwright suite (`npm run test:browser`) after any cadence/threshold change |

## Risks

- `VACUUM FULL` locks pruned tables briefly (writes pause; reads wait). Mitigation:
  monthly, off-peak, tables are small; the collector's next slot simply claims fresh.
- Pruning is irreversible. Mitigation: `R ≥ 180` floor, dry-run counts reviewed,
  archive-first option, explicit owner sign-off per phase (status DRAFT → APPROVED).
- Org-level quota: other projects in the org (12 exist) count toward the same 500 MB.
  Mitigation: Option 2's report is per-project; check org usage in the Supabase
  dashboard when the alert fires — the fix may belong to a different project.
- Cadence change touches slot logic. Mitigation: forward migration only, fixture
  contracts first, verify two live slots before closing (same pattern as the
  2026-11-14 maintenance release).

## Owner decisions (recorded 2026-12-13/14)

1. Retention: prune at 400 days; destruction accepted; no archive (Option 4 dropped).
2. Cadence: stay at 5 minutes and prune (Option 3 dropped).
3. Alerts: tracking GitHub issue + failing weekly job approved (Option 2 as specced).

Implementation notes: monthly cron `status-retention-monthly` (`15 4 1 * *`) is
active in production and deletes nothing until data ages past 400 days; every run
(dry or real) appends to `status_prune_log`. `VACUUM FULL` is not automated:
autovacuum reclaims dead space for reuse, which keeps the file near live size when
pruning runs monthly from the start; revisit only if `pg_database_size` diverges
from live bytes noticeably.
