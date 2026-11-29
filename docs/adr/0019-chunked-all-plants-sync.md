# Chunked `AllPlants` sync with script-maintained in-stock `Plants`

## Context

ADR-0005 synced only in-stock batches (`stock > 0`) from Access into `Plants` via a single
full-table `replacePlants` rewrite. Nursery reconciliation also needs zero-stock and historical
batches (~24k rows × 43 columns) in Google Sheets, which is too large to serialize and rewrite
wholesale on every Access sync. At the same time, existing Google Sheets reports read `Plants`
assuming **in-stock plants only**, and Android devices need fast stock-gated syncs.

## Decision

Split the Sheet into two tabs maintained by Apps Script and switch Access→Sheet plant uploads to
diff-only range chunks:

- **Fixed numeric chunks into `AllPlants` (`syncPlantsChunk`):** Access hashes batches locally per
  fixed numeric `[fromAc, toAc)` bucket (relying on the domain invariant that Access `Ac Number` is
  strictly numeric — no non-numeric overflow path is needed) and uploads only changed buckets one at
  a time. Each bucket's local hash is saved only after a confirmed `ok` response, aborting on first
  error so initial backfill or network drops resume cleanly. Apps Script replaces only the
  contiguous `[fromAc, toAc)` slice in place when sorted, falling back to a full merge-and-sort
  (`rebuild`) to self-heal manual re-sorts or header changes.
- **Script-maintained plain-value `Plants` tab:** On every `syncPlantsChunk`, Apps Script keeps
  `Plants` in lockstep with **in-stock rows only** (`PotsInNursery + TubesInNursery + MiscInNursery
  + StockInNursery > 0`) using the same sorted `[fromAc, toAc)` slice replace (or rebuilding
  `Plants` from `AllPlants` if `Plants` was cleared/deleted). Zero-stock chunks that do not touch
  `Plants` skip both `Plants` writes and device fingerprint refreshes.
- **Ownership boundary for predicted stock:** `AllPlants` is written exclusively by Access
  (`syncPlantsChunk`). Device predicted-stock mutations (sales, culls, repots) continue to update
  `Plants` only, leaving transiently zeroed rows on `Plants` until Access reverse-sync +
  `syncPlantsChunk` reconciles both tabs (while `parseDevicePlants` hides zero-stock rows from
  devices immediately).
- **Device sync & rollout compatibility:** Device sync (`plantListSync` / `getPlants`) reads only
  the in-stock `Plants` tab with column-span projection (skipping heavy text columns) and chunked
  `DocumentCache` keyed by `plantListFingerprint`; omitted-fingerprint pulls (manual ↻) bypass
  `DocumentCache` per ADR-0016. Legacy `replacePlants` remains in `Code.gs` only as rollout-time
  compatibility (writing `Plants` only, never `AllPlants`) and can be removed once Access is
  upgraded.

## Considered Options

- **Single `Plants` tab holding all ~24k rows (filtered on device reads):** Rejected because
  existing Google Sheets reports assume `Plants` contains in-stock rows only, and reading ~24k rows
  made cold-cache device pulls and in-stock fingerprint refreshes ~5× slower (risking 30s timeouts
  on older APKs).
- **Google Sheets `=FILTER` formula on `Plants` reading `AllPlants`:** Rejected because any stray
  cell edit in `Plants` breaks the entire tab with `#REF!` (breaking both reports and device syncs),
  column-order changes in Access would silently break hardcoded formula columns, every chunk write
  would trigger a 1M-cell sheet recalculation, and predicted-stock writes would have to target
  `AllPlants` and wait on formula recalculation.

## Consequences

- `AllPlants` holds the complete Access catalogue for reconciliation and historical lookups, while
  `Plants` stays strictly in-stock for existing Sheet reports and fast device syncs.
- Manual edits made directly inside `AllPlants` do not appear in `Plants` until the next sync (Access
  remains the authority).
- First Access launch after rollout runs a one-time resumable backfill; subsequent launches and
  "Sync now" runs upload only changed buckets.
