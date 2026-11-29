# Chunked all-plants Access→Sheet sync (`syncPlantsChunk`)

## Context

ADR-0005 synced only in-stock batches (`stock > 0`) from Access via a single full-table
`replacePlants` POST. Nursery reporting and reconciliation also need zero-stock and historical
accessions (~24k batches × 43 columns, >1M cells) on the `Plants` tab, which is too large to
serialize, upload, and rewrite wholesale on every sync. At the same time, Android devices must keep
receiving only in-stock accessions without paying the cost of reading heavy text columns
(`Description`, `Cultivation Notes`) or scanning all ~24k rows on every tick.

## Decision

Split responsibility between Access→Sheet catalogue mirroring and Sheet→device stock filtering:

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
- **Apps Script (`handleSyncPlantsChunk_`):** replaces only the contiguous `[fromAc, toAc)` slice on
  `Plants` in place when rows are already sorted by numeric `Ac Number`, falling back to a full
  merge-and-sort (`rebuild`) to self-heal manual re-sorts or header changes. Skips recomputing the
  device plant-list fingerprint when neither the replaced slice nor the incoming chunk has in-stock
  rows. `replacePlants` remains for backwards compatibility during rollout.
- **Sheet→device (`plantListSync` / `getPlants`):** `readDevicePlantValues_` projects only the
  lightweight device column spans (skipping `Description` and `Cultivation Notes`), and
  `parseDevicePlants` filters to `PotsInNursery + TubesInNursery + MiscInNursery + StockInNursery > 0`
  (leaving legacy sheets without stock columns unfiltered). Parsed in-stock plants are cached in
  chunked `DocumentCache` (6h TTL) keyed by `plantListFingerprint`:
  - Matching fingerprint with no stock-mutating queues (including `printLabels`-only) skips reading
    `Plants` completely (`unchanged: true`).
  - Stale non-blank fingerprint serves directly from `DocumentCache` when warm.
  - Omitted/blank fingerprint (manual ↻ force-refresh or empty device cache, ADR-0016) bypasses
    `DocumentCache`, reads `Plants` fresh, and refreshes both the cached fingerprint and
    `DocumentCache` so manual Sheet edits self-heal.

## Consequences

The `Plants` tab holds the complete Access catalogue (~24k rows) while unchanged Access syncs stay
at baseline speed (~12–14s, 0 plant POSTs) and steady-state single-bucket edits upload only the
changed 500-accession slice. Android devices remain stock-gated (~1,800 rows) with fast warm-cache
and unchanged ticks, while manual ↻ preserves ADR-0016's fresh-read guarantee. First launch after
rollout runs a one-time resumable backfill (~17m for ~24k rows).
