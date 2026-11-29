# Chunked all-plants Access→Sheet sync (`syncPlantsChunk`)

## Context

ADR-0005 synced only in-stock batches (`stock > 0`) from Access into `Plants` via a single
full-table `replacePlants` POST. Nursery reconciliation also needs zero-stock and historical
accessions (~24k batches × 43 columns, >1M cells) in Google Sheets, which is too large to
serialize, upload, and rewrite wholesale on every sync. At the same time, existing Google Sheets
reports read `Plants` assuming **in-stock plants only**, and Android devices must keep receiving
only in-stock accessions quickly without reading 24k rows or heavy text columns (`Description`,
`Cultivation Notes`).

## Decision

Split the Sheet into two tabs (`AllPlants` + `Plants`) maintained by Apps Script:

- **Access→Sheet (`syncPlantsChunk`):** `qryPlantsExport` exports all non-null `Ac Number` rows
  (in-stock and zero-stock) ordered by `Ac Number`. `modPlantSync.bas` scans in bulk via
  `GetRows(500)`, groups into fixed 500-accession buckets `[bucket * 500, (bucket + 1) * 500)`,
  hashes raw values locally against `tblPlantBucketHashes`, and skips unchanged buckets with zero
  JSON serialization and zero HTTP calls. Changed buckets POST `syncPlantsChunk` one at a time,
  saving each hash only on a confirmed `ok: true` response and aborting on first error so initial
  backfill or interruptions resume cleanly. Access uses a 120s HTTP receive timeout (`T_RECEIVE`) to
  outlast the 30s Apps Script document lock and rare full-sheet self-heal rebuilds (~75s on ~24k
  rows). Sync runs on Access launch (`Form_Load`) and via the manual "Sync now" button (bucket-hash-
  gated; `ForceSyncAllPlants` clears hashes for an admin full re-upload).
- **Apps Script (`handleSyncPlantsChunk_`):**
  - Writes the full chunk (in-stock and zero-stock) to **`AllPlants`** by replacing only the
    contiguous `[fromAc, toAc)` slice in place when sorted by numeric `Ac Number`, falling back to
    a full merge-and-sort (`rebuild`) to self-heal manual re-sorts or header changes.
  - Keeps **`Plants`** in lockstep as plain values containing **in-stock rows only**
    (`PotsInNursery + TubesInNursery + MiscInNursery + StockInNursery > 0`, `filterInStockRows`),
    using the same sorted `[fromAc, toAc)` slice replace (or rebuilding `Plants` from `AllPlants`
    if `Plants` was cleared/deleted). Plain values are preferred over a Sheets `=FILTER` formula so
    zero-stock chunks never trigger 1M-cell recalculations, column reordering cannot break
    hardcoded letters, and stray edits cannot `#REF!` the whole tab.
  - Zero-stock chunks that do not touch `Plants` skip both `Plants` writes and fingerprint refresh.
  - `replacePlants` remains for backwards compatibility during rollout.
- **Sheet→device (`plantListSync` / `getPlants`):** reads the smaller in-stock **`Plants`** tab
  (~1,800 rows), projects only lightweight device column spans (`readDevicePlantValues_`), filters
  `stock > 0` (`parseDevicePlants`, dropping transiently zeroed predicted-stock rows immediately),
  and caches the parsed list in chunked `DocumentCache` (6h TTL) keyed by `plantListFingerprint`:
  - Matching fingerprint with no stock-mutating queues (including `printLabels`-only) skips reading
    `Plants` completely (`unchanged: true`).
  - Stale non-blank fingerprint serves directly from `DocumentCache` when warm.
  - Omitted/blank fingerprint (manual ↻ force-refresh or empty device cache, ADR-0016) bypasses
    `DocumentCache`, reads `Plants` fresh, and refreshes both the cached fingerprint and
    `DocumentCache` so manual Sheet edits self-heal.

## Consequences

- `AllPlants` holds the complete Access catalogue (~24k rows) for reconciliation and historical
  lookups, while `Plants` stays strictly in-stock (~1,800 rows) so existing Google Sheets reports
  keep working with zero changes.
- Because `Plants` stays ~1,800 rows instead of ~24k, in-stock chunk fingerprint refreshes,
  cold-cache `plantListSync` / `getPlants` pulls (~5–6s vs ~29s on 24k rows), and predicted-stock
  syncs stay fast, eliminating timeout risk for older APKs.
- Unchanged Access syncs stay at baseline speed (~12–15s, 0 plant POSTs), and first launch after
  rollout runs a one-time resumable backfill (~10m for ~24k rows).
