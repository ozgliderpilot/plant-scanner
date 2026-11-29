# Access → Google Sheets plant sync (nursery PC setup)

Pushes the full plant catalogue (both in-stock and zero-stock batches) from the nursery's Access
front-end (`GFRBG.mdb`) to the Apps Script web app via `syncPlantsChunk` — a chunked, diff-only
sync into the `AllPlants` tab, sliced into fixed 500-accession buckets (`[fromAc, toAc)`). Apps
Script keeps the `Plants` tab synced with **in-stock plants only** (`Pots + Tubes + Misc + Stock > 0`),
so both Google Sheets reports and Android devices continue to see only in-stock accessions.

Runs on **Access launch** and via the manual **"Sync now"** button (no 10-minute background timer
required). Because each 500-accession bucket is hashed locally, only the first run performs the
initial multi-chunk backfill; subsequent launches and "Sync now" clicks upload only the few buckets
that actually changed.

The VBA lives in [`backend/access/modPlantSync.bas`](../../backend/access/modPlantSync.bas) — reverse
sync, chunked push routine, per-bucket change detection (`tblPlantBucketHashes`), and HTTP POST. It
also embeds the export query (`PLANTS_SQL`): Batches ⋈ Species on `Id No`, all 43 columns, all
non-null accessions ordered by `Ac Number` — and auto-creates/refreshes it (`qryPlantsExport`) on
every run.

## One-time setup

> If the front-end opens straight into the volunteer menu with no navigation pane or ribbon, hold
> **Shift** while opening `GFRBG.mdb` to bypass the startup lock-down — that gives you the navigation
> pane and full menus needed for the steps below.

1. **The query is created automatically.** `modPlantSync` builds `qryPlantsExport` on its first run if
   it's missing (from its embedded `PLANTS_SQL`), so there's no manual query step. It also **rewrites
   the query's SQL from `PLANTS_SQL` on every run** — `PLANTS_SQL` is the single source of truth for
   the export columns, so don't hand-edit `qryPlantsExport`; any manual change is overwritten on the
   next sync.

2. **Import the module.** VBA editor (Alt+F11) → File → Import File… → select
   `backend/access/modPlantSync.bas`.

3. **Set the URL + secret as Windows environment variables (nursery PC only).** The module reads them
   at run time from user environment variables — they are *not* stored in the database — so any copy
   taken home (without the variables) silently skips syncing. From a Command Prompt on the nursery PC:

   ```
   setx GFRBG_SYNC_URL    "https://script.google.com/macros/s/XXXX/exec"
   setx GFRBG_SYNC_SECRET "your-shared-secret"
   ```

   `GFRBG_SYNC_SECRET` must match the GAS Script Property `SHARED_SECRET`. After running `setx`, fully
   close and reopen Access so it picks up the new values (`Environ` reads the environment captured at
   launch). If either variable is missing, `SyncPlants` does nothing.

4. **Wire launch sync.** On the switchboard / main menu form in Design view → Property Sheet →
   **Event** tab → **On Load**, choose `[Event Procedure]` and put:
   ```vba
   Private Sub Form_Load()
       modPlantSync.SyncPlants              ' silent; errors swallowed
   End Sub
   ```

5. **Add a "Sync now" button.** Place a button on the form → On Click event:
   ```vba
   Private Sub btnSyncNow_Click()
       modPlantSync.SyncPlants True, True   ' shows summary/errors; still bucket-hash-gated
   End Sub
   ```

6. **Trusted Location.** File → Options → Trust Center → Trust Center Settings → Trusted Locations →
   add the folder holding `GFRBG.mdb`, so VBA runs each launch without the macro-security prompt.

## How it behaves

- **Sync runs only where both environment variables are set** (the nursery PC). On any other copy
  `SyncPlants` exits immediately and never contacts Google — that's the home-copy safeguard. Use
  `SyncSelfTest` in the Immediate window to check: its `config:` line reports each variable SET or
  MISSING (it never prints the secret value) and prints how many buckets would upload vs skip.
- **Per-bucket diffing (`tblPlantBucketHashes`).** Every run scans `qryPlantsExport` in a single
  read-only pass, groups rows into fixed 500-accession buckets (`0–499`, `500–999`, …), and hashes
  raw values directly in memory (no JSON building/escaping for unchanged buckets). Any bucket whose
  hash matches `tblPlantBucketHashes` is skipped with zero network calls.
- **First run & resumable backfill.** The first run uploads every bucket one 500-row chunk at a time
  (showing progress in Access's bottom-left status bar). Each bucket's hash is saved **only on a
  confirmed `ok` response**; if the network drops mid-way, Access stops immediately (avoiding a
  cascade of timeouts) and resumes from the unfinished bucket on the next launch or "Sync now".
- **Admin full re-upload.** Because `SyncPlants` stays bucket-hash-gated (so "Sync now" remains fast),
  run `modPlantSync.ForceSyncAllPlants` from the Immediate window if you ever need to clear
  `tblPlantBucketHashes` and force a full re-upload of every bucket.
- A **re-entrancy guard** prevents overlapping syncs.
- Each successful action is timestamped on the **`SyncStatus`** tab of the Sheet (rolling log of
  the last 500 sync events, newest first; columns Event, Direction, Last Sync, Detail, Device
  Prefix), so you can see recent plant chunk pushes from Access and pulls / pushes with devices.
  Device Prefix is the requesting device's two-digit prefix when a device is a party; blank for
  Access↔Sheet-only events.

## Notes / gotchas

- The push uses `MSXML2.ServerXMLHTTP.6.0` with short timeouts; it follows the Apps Script
  302-redirect automatically.
- `SyncPlants` on launch never shows UI. Use the button (`showErrors:=True`) for manual checks.
- The `AllPlants` sheet holds all 43 Access columns for both in-stock and zero-stock batches,
  sorted by `Ac Number`. Apps Script keeps the `Plants` sheet in lockstep with **in-stock batches
  only** (`stock > 0`), so Google Sheets reports and Android phones continue to see only in-stock
  plants and stay fast.
