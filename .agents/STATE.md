## Domain fixes + collector re-enabled - 2026-12-13

- Owner-approved re-enable after capacity check: Supabase DB is 27.5 MB of the 400 MB lease cap. Lease `github-actions` set `enabled=true`; cron jobs `status-uptime-5m` (*/5) and `status-rebuild-daily` (03:03 UTC) both active. Verified live: batches committed 2026-12-13 15:50 and 15:55 UTC, `status_current.generated_at` fresh, public board on both domains shows current checks with latencies. GitHub var `STATUS_COLLECTION_BACKEND=atomic` set (scheduled GH uptime jobs skip by design) and the `uptime` workflow re-enabled for manual recovery dispatch only. Supersedes the 2026-11-14 pause notes below; the 400 MB auto-stop guard in the cron jobs remains the safety net.
- Vercel domains were missing, not DNS: attached `theprawnstatus.hong-yi.me` to project `theprawnstatus` and `gmaplist.hong-yi.me` to project `gmaplists` (both previously unassigned; DNS CNAMEs were already correct). Fresh certs auto-issued; all three subdomains verified HTTP 200 over validated TLS. `sgbuslaobu.hong-yi.me` needed no change (transient timeout; domain was attached and healthy). Deploys remain automatic via GitHub-linked projects on `main`.
- Health checker unchanged: `HEALTH_PAT` secret still valid (scheduled runs succeeded 2026-12-11 and 12-12; 12-09/12-10 failures were a transient 403 rate-limit/permission error in `fetchOrgRepoFacts`). No rotation performed.
- Tokens pasted into chat during this work must be treated as exposed: owner to revoke/rotate them in GitHub/Vercel settings. Values are intentionally not recorded here.
- Storage robustness implemented per owner decisions 2026-12-13 (prune 400d destruction OK, stay 5-min, GitHub-issue alert yes; `SPEC-storage-robustness.md` now APPROVED, hosted copy https://romoyx03ox6g.postplan.dev): migrations `20261214010000` + forward fix `20261214020000` add `status_capacity_report()` and chunked single-transaction `prune_status_data()` (180-day floor, dry-run, `status_prune_log`); weekly `capacity-check` workflow alerts at ≥70% of cap and fails at ≥87.5%; monthly `status-retention-monthly` cron active (deletes nothing until data passes 400 days). SQL contract extended (21 checks pass on disposable PG17); prod dry-run and real zero-row prune verified. Procedure-with-COMMIT design failed under pg_cron/Management-API transactions in prod and was replaced by the function form before activation.

## Scheduled reliability fixes - 2026-11-15

- Implemented the approved maintenance corrections: non-recursive Git tree reads, pinned Vercel cleanup checkout, preview-only cleanup retention, direct `status_current` summary reads, the cron template placeholder guard, and removal of the unreachable data-branch return.
- Local validation passed: 109 Vitest tests, lint, production build, diff check, Playwright browser test suite (27 cases passed), PowerShell cleanup test fixture (`cleanup-deployments.test.ps1` passed), and isolated PostgreSQL SQL/parity contracts (`sql_contract.py`, `projection_parity.py` passed). No remote service, deployment, migration, or paused collector was invoked.
- All scheduled reliability items are fully validated locally. Next: commit and push changes when ready.

## Portability maintenance - 2026-09-27

- Documented platform-neutral npm and optional PowerShell 7 maintenance invocation. Cleanup remains an explicit remote operation; no service or cleanup ran.

# Current production exception

2026-09-14 09:35 SGT emergency: status-uptime-5m Cron job 1 is now INACTIVE after the Vercel team reached 100% of its Fluid Active CPU allowance. This stops automatic external website probes; existing observations, the enabled collector lease and daily rebuild are retained. GitHub STATUS_COLLECTION_BACKEND remains atomic, so its recurring fallback jobs are skipped. Do not reactivate five-minute polling until CPU attribution and a budgeted cadence are reviewed. Historical data remains in Supabase. See the portfolio incident report; scheduled requests removed are not measured CPU savings.

## Live operations - 2026-11-14

`uptime.yml` is disabled and the Supabase `github-actions` lease is `enabled: false`, verified by the successful Pause status collector run 43602818732. Migration `20261114000000_status_expect_default` is applied to production and present in the live migration ledger. Vercel cleanup run 43656575386 completed with 26 stale deployments deleted, 95 retained, zero API errors, and one no-production project safely skipped. Do not re-enable either collector entry point without a reviewed capacity decision.

# Project State

2026-09-13: Supabase Cron and atomic storage are enabled; the 13:00 and 13:10 UTC runs each committed one batch of 22 observations. The 13:05 request failed before acquiring a lease: Supabase edge logs show HTTP 504 on claim_status_collection, returned as collector HTTP 503. Original sample, archived-summary and health fingerprints still match. A real full rebuild and desktop/mobile history checks pass. The follow-up retries HTTP 502/503/504 once after 250 ms within the original 15-second database deadline, using the exact same body. An uncertain claim can return busy without duplicate probes; identical commit retries use the existing idempotence contract. Authorization/rate-limit failures and invalid successful response bodies are not retried.

Next: pass hosted checks, merge and deploy the gateway-recovery fix, then observe two consecutive recurring slots and publish the HTML/Markdown checkpoint. Keep the original failed response in the evidence. All data stays in Supabase. At 400 MB the collector and only its two Cron jobs disable while history remains readable. Monthly quota fit and sustained growth remain unproven.

The pg_net installation has a public-extension namespace advisor warning; pg_net 0.20.4 reports non-relocatable. Its objects and permissions need inspection before considering a move; do not drop it or delete retained operational evidence. No Edge secret setting was applied after HTTP 403; the unused request secret remains in Vault.

## Maintenance hardening - 2026-11-14

Implemented and pushed the reviewed maintenance hardening: cleanup guard, collector normalization and forward migration, conflict recovery, tree-based Git health reads, enriched health history, dashboard efficiency, and obsolete keepalive removal. Unit (109), lint, type, production-build, browser (27 fixture-configured cases), offline PowerShell guard, and isolated PostgreSQL/Deno/PostgREST collector contracts pass. The forward migration is live, collector pause is verified, and cleanup completed successfully.
