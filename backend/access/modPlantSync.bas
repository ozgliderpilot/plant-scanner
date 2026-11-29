Attribute VB_Name = "modPlantSync"
Option Compare Database
Option Explicit

' ============================================================================
'  modPlantSync  -  the nursery PC's two-way sync with the Google Apps Script
'  web app. Lives in the FRONT-END (GFRBG.mdb). One SyncPlants run does, in order:
'    1. Sales-in (reverse sync): pull "Pending" Sales rows out of the Sheet,
'       decrement the matching Batches stock in Access (or set a row aside as
'       "NoMatch" when it can't be applied), then mark each row on the Sheet.
'    1b. Culls-in (reverse sync): same handshake for "Pending" Culls rows, with
'       a stricter single-type deduction rule and a StockPlant skip path.
'    1c. Print-labels-in (reverse sync): Pending PrintQueue rows -> Access PrintQueue
'       insert + Batches print-tracking fields (NoPrinted / NoLastPrinted /
'       LabelsLastPrinted), ledgered by queue_id.
'    1d. Repots-in (reverse sync): Pending Repots rows -> absolute Batches stock
'       counts (T/P/M/Stock) + three *ForSale flags, ledgered by repot_id.
'    2. Plant push ("syncPlantsChunk"): chunked, diff-only sync of ALL plants
'       (both in-stock and zero-stock) from qryPlantsExport into the "AllPlants"
'       sheet, sliced into fixed 500-accession buckets ([fromAc, toAc)).
'       Only buckets whose local hash changed since the last successful upload
'       (stored in tblPlantBucketHashes) are uploaded. Apps Script keeps the
'       in-stock "Plants" sheet (reports + Android devices) in lockstep with
'       AllPlants, writing only rows with stock > 0.
'  Reverse-sync phases run FIRST so the same run's push already reflects the freshly
'  updated stock (a just-sold-out or just-repotted accession is correct on the Sheet now).
'
'  Wiring (see docs/deploy/access.md):
'    * On launch (switchboard Form_Load / AutoExec):  modPlantSync.SyncPlants
'    * "Sync now" button On Click:                    modPlantSync.SyncPlants True, True
'    * Admin full re-upload (Immediate window):       modPlantSync.ForceSyncAllPlants
'
'  Design (mirrors the Android app):
'    * Re-entrancy guard (mPushing) so a slow POST can't overlap another call
'      -- the Access analog of the app's cloudMutex serializing cloud ops. Both
'      phases share the one guard so two runs can't deduct the same rows at once.
'    * Silent launch path swallows all errors (no popups); the manual button can
'      show them (showErrors:=True).
'    * Per-bucket change detection (PLANT PUSH ONLY): each 500-accession bucket
'      is hashed directly from raw field values (no JSON build/escape unless the
'      hash changed) and compared against tblPlantBucketHashes. Each bucket's
'      hash is saved ONLY on a confirmed ok response, and a failed POST aborts
'      the rest of the batch immediately so the next launch resumes cleanly.
'      Reverse sync (sales/culls/print/repots) is NOT hash-gated -- it runs
'      every time.
'
'  Idempotency for sales-in -- the "never double-deduct" mechanism:
'    The decrement against the live Access DB is local and irreversible, so the
'    Sheet's sync_status is a human-visible MIRROR, not the safety net. The local
'    ledger tblAppliedSales(receipt, item_seq) is the authority on "already
'    applied": the decrement and the ledger insert happen in ONE DAO transaction,
'    so a Sheet-flip that fails after a successful deduct simply re-flips next run
'    (the ledger blocks a second decrement). The ledger is auto-created on first
'    run, mirroring how EnsureQueryDef_ auto-creates qryPlantsExport.
'    Synced (and cull StockPlant) ledger rows are terminal: Pending pulls only
'    re-flip the Sheet. NoMatch is clearable: an operator resets Sheet sync_status
'    to Pending, Access deletes that NoMatch ledger row, and the normal apply path
'    re-runs (batch may now exist). Same clear-and-retry for culls/print/repots.
' ============================================================================

' ---- Configuration via Windows environment variables ----------------------
'  The web app URL and shared secret are read at RUN TIME from these Windows user environment
'  variables -- they are NOT stored in the database. If either is missing the sync is skipped, so a
'  copy of the database taken home (where the variables aren't set) will never push to Google Sheets.
'  Only the nursery PC has them. Set them once, from a Command Prompt on the nursery PC:
'      setx GFRBG_SYNC_URL    "https://script.google.com/macros/s/XXXX/exec"
'      setx GFRBG_SYNC_SECRET "your-shared-secret"
'  then fully close and reopen Access (Environ reads the environment captured when the process starts).
Private Const ENV_URL    As String = "GFRBG_SYNC_URL"
Private Const ENV_SECRET As String = "GFRBG_SYNC_SECRET"
Private Const QUERY_NAME As String = "qryPlantsExport"

' Local idempotency ledger for the sales-in reverse sync. Auto-created on first run (EnsureLedger_),
' PK (receipt, item_seq). A Synced row here means "this sale has already been deducted from Access
' stock" and is never deducted again even if the Sheet flip failed last run. A NoMatch row is
' clearable when the Sheet is reset to Pending (#124).
Private Const LEDGER_NAME As String = "tblAppliedSales"

' Local idempotency ledger for the culls-in reverse sync. Auto-created on first run,
' PK (cull_id). A Synced/StockPlant row means "this cull has already been processed"; NoMatch is
' clearable on Pending retry (#124).
Private Const CULL_LEDGER_NAME As String = "tblAppliedCulls"

' Local idempotency ledger for print-label reverse sync. Auto-created on first run,
' PK (queue_id). Synced = already applied to PrintQueue + Batches print tracking; NoMatch clearable
' on Pending retry (#124).
Private Const PRINT_LEDGER_NAME As String = "tblAppliedPrintLabels"

' Local idempotency ledger for repot reverse sync. Auto-created on first run,
' PK (repot_id). Synced = absolute stock + ForSale flags already applied; NoMatch clearable on
' Pending retry (#124).
Private Const REPOT_LEDGER_NAME As String = "tblAppliedRepots"

' The export query is (re)created automatically on first run if missing (see EnsureQueryDef_), so the
' nursery PC needs no manual query setup. This SELECT is the single source of truth for the export
' columns (Batches + Species joined on [Id No], ALL stock levels: both in-stock and zero-stock).
Private Const PLANTS_SQL As String = "SELECT b.[Ac Number], b.[Id No], b.[Source], b.[Material Type], b.[Date of Sowing/Cutting], b.[Date Potted], b.[LabelsLastPrinted], b.[NoLastPrinted], b.[NoPrinted], b.[PotsInNursery], b.[TubesInNursery], b.[PotsForSale], b.[TubesForSale], b.[MiscInNursery], b.[MiscForSale], b.[StockInNursery], b.[RBGSourced], b.[CBD], s.[Genus], s.[Species], s.[Cultivar], s.[Family], s.[Plant Type], s.[Common Name], s.[Origin], s.[Description], s.[Cultivation Notes], s.[Flowers In], s.[Sun/Shade], s.[Coast Tolerant], s.[Drought Tolerant], s.[Frost Tender], s.[Wet/Dry], s.[Soil Type], s.[Weed Potential], s.[Australian/Exotic], s.[WidthLower], s.[HeightLower], s.[WidthUpper], s.[HeightUpper], s.[Photo], s.[Flower Colour], s.[PotSuitable] FROM Batches AS b LEFT JOIN Species AS s ON b.[Id No] = s.[Id No] WHERE b.[Ac Number] IS NOT NULL ORDER BY b.[Ac Number];"

' ---- Chunked plant-sync settings (fixed numeric Ac Number buckets) ----------
' Each bucket covers [bucket_id * 500, (bucket_id + 1) * 500), capping each HTTP POST at <= 500 rows.
Private Const PLANT_BUCKET_SIZE  As Long = 500
Private Const BUCKET_HASH_TABLE  As String = "tblPlantBucketHashes"

' ---- HTTP timeouts (ms): resolve, connect, send, receive -------------------
' Keep resolve/connect short (5s) so an offline PC fails fast, while receive (120s) outlasts
' Apps Script's 30s document lock and a rare full-sheet self-heal rebuild (~77s on ~24k rows).
Private Const T_RESOLVE As Long = 5000
Private Const T_CONNECT As Long = 5000
Private Const T_SEND    As Long = 10000
Private Const T_RECEIVE As Long = 120000

Private mPushing As Boolean   ' re-entrancy guard

' Public entry point (wired on launch and on the "Sync now" button).
'   force:=True       kept for backward compatibility with existing "Sync now" buttons
'                     (modPlantSync.SyncPlants True, True). Plant buckets stay hash-gated so
'                     clicking "Sync now" only uploads changed buckets; use ForceSyncAllPlants
'                     for an admin full re-upload of every bucket.
'   showErrors:=True  surfaces message boxes (use on the manual button, NOT silent launch).
Public Sub SyncPlants(Optional ByVal force As Boolean = False, _
                      Optional ByVal showErrors As Boolean = False)
    ' Sync is enabled only on a machine that has BOTH environment variables set (the nursery PC).
    ' On any other copy (e.g. taken home) they are blank, so we do nothing and never push.
    Dim url As String, secret As String
    url = Environ$(ENV_URL)
    secret = Environ$(ENV_SECRET)
    If Len(url) = 0 Or Len(secret) = 0 Then
        If showErrors Then MsgBox "Sync is turned off on this PC." & vbCrLf & _
            "(" & ENV_URL & " / " & ENV_SECRET & " are not set, so this copy won't update Google Sheets.)", _
            vbInformation, "Plant sync"
        Exit Sub
    End If

    If mPushing Then Exit Sub          ' a previous sync is still running
    mPushing = True
    On Error GoTo Done

    ' ---- Phase 1: reverse sync, BEFORE the plant push ----------------------------------------------
    ' Pull "Pending" Sales/Culls/PrintQueue/Repots rows from the Sheet and apply to Access, then mark
    ' them "Synced". Runs every call (not hash-gated). Self-healing -- a network/parse hiccup just
    ' retries next run and local ledgers block any double-apply -- so we never let a Phase 1 failure
    ' abort the plant push: swallow its errors here, then restore the push's handler.
    On Error Resume Next
    ApplyPendingSales_ url, secret
    ApplyPendingCulls_ url, secret
    ApplyPendingPrintLabels_ url, secret
    ApplyPendingRepots_ url, secret
    On Error GoTo Done

    ' ---- Phase 2: plant push (chunked, diff-only syncPlantsChunk across ALL plants) ----------------
    Dim totalPlants As Long, totalBuckets As Long
    Dim bucketsSynced As Long, plantsSynced As Long
    Dim aborted As Boolean

    SyncPlantBuckets_ url, secret, False, totalPlants, totalBuckets, bucketsSynced, plantsSynced, aborted

    If aborted Then
        If showErrors Then
            If plantsSynced > 0 Then
                MsgBox "Sync did not finish (" & plantsSynced & _
                    IIf(plantsSynced = 1, " accession", " accessions") & _
                    " uploaded so far) - please try again to resume.", _
                    vbExclamation, "Plant sync"
            Else
                MsgBox "Sync failed - please check the internet connection and try again.", _
                    vbExclamation, "Plant sync"
            End If
        End If
    ElseIf bucketsSynced = 0 Then
        If showErrors Then MsgBox "Already up to date (" & totalPlants & _
            IIf(totalPlants = 1, " accession", " accessions") & ").", _
            vbInformation, "Plant sync"
    Else
        If showErrors Then MsgBox "Sync complete (" & totalPlants & _
            IIf(totalPlants = 1, " accession", " accessions") & " up to date).", _
            vbInformation, "Plant sync"
    End If

Done:
    Dim errNum As Long, errDesc As String
    errNum = Err.Number
    errDesc = Err.Description
    On Error Resume Next
    SysCmd acSysCmdClearStatus
    DoCmd.Hourglass False
    On Error GoTo 0
    If showErrors And errNum <> 0 Then
        MsgBox "Sync error: " & errDesc, vbExclamation, "Plant sync"
    End If
    mPushing = False
End Sub

' Admin helper: clear all saved bucket hashes and re-upload EVERY plant bucket to Google Sheets.
' Run from the Immediate window:  modPlantSync.ForceSyncAllPlants
Public Sub ForceSyncAllPlants()
    Dim db As DAO.Database
    Set db = CurrentDb
    EnsureBucketHashTable_ db
    db.Execute "DELETE FROM " & BUCKET_HASH_TABLE & ";", dbFailOnError
    Set db = Nothing
    SyncPlants False, True
End Sub

' Safe DRY RUN: scans qryPlantsExport into 500-accession buckets and prints diagnostics to the
' Immediate window. Makes NO network call and does NOT touch the Google Sheet or saved hashes.
' Run from the Immediate window:  modPlantSync.SyncSelfTest
Public Sub SyncSelfTest()
    Dim totalPlants As Long, totalBuckets As Long
    Dim wouldSyncBuckets As Long, wouldSyncPlants As Long
    Dim aborted As Boolean

    Debug.Print "--- SyncSelfTest (dry run: no network call, no Sheet/hash write) ---"
    Debug.Print "config:       " & ENV_URL & "=" & IIf(Len(Environ$(ENV_URL)) > 0, "SET", "MISSING") & _
                ", " & ENV_SECRET & "=" & IIf(Len(Environ$(ENV_SECRET)) > 0, "SET", "MISSING")
    SyncPlantBuckets_ "", "", True, totalPlants, totalBuckets, wouldSyncBuckets, wouldSyncPlants, aborted
    Debug.Print "totalPlants:  " & totalPlants
    Debug.Print "totalBuckets: " & totalBuckets & " (width=" & PLANT_BUCKET_SIZE & ")"
    Debug.Print "wouldUpload:  " & wouldSyncBuckets & " bucket(s), " & wouldSyncPlants & " plant(s)"
    If totalBuckets >= wouldSyncBuckets Then
        Debug.Print "wouldSkip:    " & (totalBuckets - wouldSyncBuckets) & " unchanged bucket(s)"
    End If
End Sub

' Immediate-window self-test for the per-row deduction arithmetic (ComputeDeduction_) -- pots, tubes,
' misc, the misc->pots overflow corners, and an unrecognized unit (the NoMatch path, which moves no
' stock) -- mirroring the SyncSelfTest precedent. VBA has no JVM/JS
' harness, so this is where the arithmetic is checked; it is deliberately NOT mirrored as a tested copy
' in core/ or shared.js (a never-executed duplicate would only drift). Makes NO network call and touches
' NO data. Run from the Immediate window:  modPlantSync.DeductSelfTest
Public Sub DeductSelfTest()
    Debug.Print "--- DeductSelfTest ---"
    '            unit     qty    P   T   M  ->  wantP wantT wantM
    PrintDeduct_ "pots",    3,  10,  5,  4,        7,    5,    4   ' pure pots: only P drops
    PrintDeduct_ "pots",    9,   2,  5,  4,        0,    5,    4   ' pots oversell clamps at 0
    PrintDeduct_ "tubes",   3,  10,  5,  4,       10,    2,    4   ' pure tubes: only T drops
    PrintDeduct_ "tubes",   9,  10,  2,  4,       10,    0,    4   ' tubes oversell clamps at 0
    PrintDeduct_ "misc",    3,  10,  5,  4,       10,    5,    1   ' pure misc, no overflow: only M drops
    PrintDeduct_ "misc",    4,  10,  5,  4,       10,    5,    0   ' misc exactly to zero, no overflow
    PrintDeduct_ "misc",    7,  10,  5,  4,        7,    5,    0   ' misc overflow (3) partly drawn from pots
    PrintDeduct_ "misc",    9,   2,  5,  4,        0,    5,    0   ' misc overflow (5) exceeds pots -> pots 0
    PrintDeduct_ "",        5,  10,  5,  4,       10,    5,    4   ' blank unit -> NoMatch: nothing moves
    PrintDeduct_ "unknown", 5,  10,  5,  4,       10,    5,    4   ' unrecognized unit -> NoMatch: nothing moves
    PrintOrderIndependence_     ' two rows of one accession: result must not depend on row order (AC)
End Sub

' Run one case through ComputeDeduction_ and print pass/fail against the expected P/T/M. P/T/M arrive
' ByVal, so ComputeDeduction_ mutates these local copies, not the caller's.
Private Sub PrintDeduct_(ByVal unit As String, ByVal qty As Long, _
                         ByVal p As Long, ByVal t As Long, ByVal m As Long, _
                         ByVal wantP As Long, ByVal wantT As Long, ByVal wantM As Long)
    ComputeDeduction_ unit, qty, p, t, m
    Debug.Print "  " & unit & " qty " & qty & " -> P=" & p & " T=" & t & " M=" & m & _
                IIf(p = wantP And t = wantT And m = wantM, "  OK", _
                    "  FAIL (want P=" & wantP & " T=" & wantT & " M=" & wantM & ")")
End Sub

' Order-independence acceptance check: two rows of the same accession applied one at a time against the
' live counts must reach the same final counts regardless of row order (proved algebraically in the
' design; pinned here on a concrete misc-overflow case so it can't silently regress).
Private Sub PrintOrderIndependence_()
    Dim pa As Long, ta As Long, ma As Long
    Dim pb As Long, tb As Long, mb As Long
    pa = 4: ta = 0: ma = 6                      ' two misc rows, qty 3 then 5 ...
    ComputeDeduction_ "misc", 3, pa, ta, ma
    ComputeDeduction_ "misc", 5, pa, ta, ma
    pb = 4: tb = 0: mb = 6                       ' ... vs qty 5 then 3, same start
    ComputeDeduction_ "misc", 5, pb, tb, mb
    ComputeDeduction_ "misc", 3, pb, tb, mb
    Debug.Print "  order-independence -> (" & pa & "," & ta & "," & ma & ") vs (" & _
                pb & "," & tb & "," & mb & ")" & _
                IIf(pa = pb And ta = tb And ma = mb, "  OK", "  FAIL")
End Sub

' Safe DRY RUN of the sales-in (reverse sync) selection, mirroring SyncSelfTest's dry-run/redacted-secret
' style. POSTs pendingSales and, for each returned row, prints how the NEXT REAL run would route it --
' Synced ledger (re-flip only), NoMatch ledger (clear + retry apply), would-deduct (one batch match), or
' NoMatch (unrecognized/blank unit, no batch, or ambiguous >1 match) -- WITHOUT decrementing stock,
' deleting ledger rows, or flipping Sheet cells. Walks the same decision tree as ApplyPendingSales_.
' Side effects are limited to the pendingSales read (SyncStatus stamp) and auto-creating the empty
' ledger if missing. Run from the Immediate window: modPlantSync.SalesInSelfTest
Public Sub SalesInSelfTest()
    Dim url As String, secret As String, body As String
    Dim sales As Collection, row As Variant, db As DAO.Database
    Dim i As Long, receipt As String, accession As String, unit As String, plantName As String, ledStatus As String
    Dim itemSeq As Long, qty As Long, matches As Long
    Dim retryNote As String

    url = Environ$(ENV_URL)
    secret = Environ$(ENV_SECRET)
    Debug.Print "--- SalesInSelfTest (dry run: no stock change, no Sheet flip) ---"
    Debug.Print "config:  " & ENV_URL & "=" & IIf(Len(url) > 0, "SET", "MISSING") & _
                ", " & ENV_SECRET & "=" & IIf(Len(secret) > 0, "SET", "MISSING")
    If Len(url) = 0 Or Len(secret) = 0 Then Exit Sub

    If Not PostJsonResponse(url, _
        "{""action"":""pendingSales"",""secret"":""" & JsonEscape(secret) & """}", body) Then
        Debug.Print "pending: POST FAILED (no ok:true response)"
        Exit Sub
    End If

    Set sales = ParsePendingSales_(body)
    Debug.Print "pending: " & sales.Count & " row(s)"
    If sales.Count = 0 Then Exit Sub

    Set db = CurrentDb
    EnsureLedger_ db
    For i = 1 To sales.Count
        row = sales.Item(i)
        receipt = CStr(row(0))
        itemSeq = row(1)
        accession = CStr(row(2))
        qty = row(3)
        unit = LCase$(Trim$(CStr(row(4))))
        plantName = CStr(row(5))

        ledStatus = LedgerStatus_(db, receipt, itemSeq)
        If ledStatus = "Synced" Then
            Debug.Print "  " & receipt & "#" & itemSeq & " acc=" & accession & " " & unit & " x" & qty & _
                        " -> already ledgered 'Synced'" & _
                        IIf(NeedsPlantEnrichment_(plantName), _
                            " (would re-flip + enrich)", " (would re-flip only)")
        Else
            ' No ledger row, or NoMatch (real run would delete NoMatch then re-apply).
            retryNote = IIf(ledStatus = "NoMatch", "clear NoMatch + retry: ", "")
            If Not IsSellUnit_(unit) Then
                Debug.Print "  " & receipt & "#" & itemSeq & " acc=" & accession & " unit=[" & unit & "]" & _
                            " -> " & retryNote & "NoMatch (unrecognized/blank unit)"
            Else
                matches = CountBatchMatches_(db, accession)
                Select Case matches
                    Case 1
                        Debug.Print "  " & receipt & "#" & itemSeq & " acc=" & accession & " " & unit & " x" & qty & _
                                    " name=[" & plantName & "]" & _
                                    IIf(NeedsPlantEnrichment_(plantName), _
                                        " -> " & retryNote & "would deduct + enrich", _
                                        " -> " & retryNote & "would deduct (status only)")
                    Case 0
                        Debug.Print "  " & receipt & "#" & itemSeq & " acc=" & accession & _
                                    " -> " & retryNote & "NoMatch (no batch / non-numeric accession)"
                    Case Else
                        Debug.Print "  " & receipt & "#" & itemSeq & " acc=" & accession & _
                                    " -> " & retryNote & "NoMatch (ambiguous: " & matches & " batches)"
                End Select
            End If
        End If
    Next i
End Sub

' Immediate-window self-test for cull deduction arithmetic (ComputeCullDeduction_) — single-type clamp,
' no misc->pots overflow. Run: modPlantSync.CullDeductSelfTest
Public Sub CullDeductSelfTest()
    Debug.Print "--- CullDeductSelfTest ---"
    PrintCullDeduct_ "pots", 1, 0, 4, 0, 0, 4, 0   ' issue example: don't touch tubes
    PrintCullDeduct_ "tubes", 3, 10, 5, 4, 10, 2, 4
    PrintCullDeduct_ "misc", 7, 10, 5, 4, 10, 5, 0  ' no overflow to pots
    PrintCullDeduct_ "pots", 9, 2, 5, 4, 0, 5, 4
End Sub

Private Sub PrintCullDeduct_(ByVal unit As String, ByVal qty As Long, _
                             ByVal p As Long, ByVal t As Long, ByVal m As Long, _
                             ByVal wantP As Long, ByVal wantT As Long, ByVal wantM As Long)
    ComputeCullDeduction_ unit, qty, p, t, m
    Debug.Print "  " & unit & " qty " & qty & " -> P=" & p & " T=" & t & " M=" & m & _
                IIf(p = wantP And t = wantT And m = wantM, "  OK", _
                    "  FAIL (want P=" & wantP & " T=" & wantT & " M=" & wantM & ")")
End Sub

' Safe DRY RUN of the culls-in selection. POSTs pendingCulls and prints routing without changing stock,
' deleting ledger rows, or flipping Sheet cells. Synced/StockPlant = re-flip only; NoMatch = clear +
' retry apply (same tree as ApplyPendingCulls_). Run: modPlantSync.CullsInSelfTest
Public Sub CullsInSelfTest()
    Dim url As String, secret As String, body As String
    Dim culls As Collection, row As Variant, db As DAO.Database
    Dim i As Long, cullId As String, accession As String, unit As String, notes As String
    Dim plantName As String, ledStatus As String
    Dim qty As Long, matches As Long
    Dim retryNote As String

    url = Environ$(ENV_URL)
    secret = Environ$(ENV_SECRET)
    Debug.Print "--- CullsInSelfTest (dry run: no stock change, no Sheet flip) ---"
    Debug.Print "config:  " & ENV_URL & "=" & IIf(Len(url) > 0, "SET", "MISSING") & _
                ", " & ENV_SECRET & "=" & IIf(Len(secret) > 0, "SET", "MISSING")
    If Len(url) = 0 Or Len(secret) = 0 Then Exit Sub

    If Not PostJsonResponse(url, _
        "{""action"":""pendingCulls"",""secret"":""" & JsonEscape(secret) & """}", body) Then
        Debug.Print "pending: POST FAILED (no ok:true response)"
        Exit Sub
    End If

    Set culls = ParsePendingCulls_(body)
    Debug.Print "pending: " & culls.Count & " row(s)"
    If culls.Count = 0 Then Exit Sub

    Set db = CurrentDb
    EnsureCullLedger_ db
    For i = 1 To culls.Count
        row = culls.Item(i)
        cullId = CStr(row(0))
        accession = CStr(row(1))
        qty = row(2)
        unit = LCase$(Trim$(CStr(row(3))))
        notes = CStr(row(4))
        plantName = CStr(row(5))

        ledStatus = CullLedgerStatus_(db, cullId)
        If ledStatus = "Synced" Or ledStatus = "StockPlant" Then
            Debug.Print "  " & cullId & " acc=" & accession & " -> already ledgered '" & ledStatus & "'" & _
                        IIf(ledStatus = "Synced" And NeedsPlantEnrichment_(plantName), _
                            " (would re-flip + enrich)", " (would re-flip only)")
        Else
            retryNote = IIf(ledStatus = "NoMatch", "clear NoMatch + retry: ", "")
            If IsStockPlantCull_(notes, unit) Then
                Debug.Print "  " & cullId & " acc=" & accession & " notes=[" & notes & "]" & _
                            " -> " & retryNote & "StockPlant (skip)"
            ElseIf Not IsSellUnit_(unit) Then
                Debug.Print "  " & cullId & " acc=" & accession & " unit=[" & unit & "]" & _
                            " -> " & retryNote & "NoMatch"
            Else
                matches = CountBatchMatches_(db, accession)
                Select Case matches
                    Case 1
                        Debug.Print "  " & cullId & " acc=" & accession & " " & unit & " x" & qty & _
                                    " name=[" & plantName & "]" & _
                                    IIf(NeedsPlantEnrichment_(plantName), _
                                        " -> " & retryNote & "would deduct + enrich", _
                                        " -> " & retryNote & "would deduct (status only)")
                    Case 0
                        Debug.Print "  " & cullId & " acc=" & accession & _
                                    " -> " & retryNote & "NoMatch (no batch)"
                    Case Else
                        Debug.Print "  " & cullId & " acc=" & accession & _
                                    " -> " & retryNote & "NoMatch (ambiguous: " & matches & ")"
                End Select
            End If
        End If
    Next i
End Sub

' ============================================================================
'  Sales-in (reverse sync): Pending Sales rows -> Access stock decrement
' ============================================================================

' Pull every "Pending" Sales row from the Sheet and route each one to a terminal state, recording the
' outcome in the local ledger:
'   * a pots/tubes/misc sale matching EXACTLY ONE Batches row -> decrement the matching stock count(s)
'     and ledger "Synced", the two in ONE DAO transaction so a crash can't leave one without the other;
'   * a row that can't be acted on -- no batch match, an ambiguous (>1) match, or an unrecognized/blank
'     unit -> ledger "NoMatch", moving NO stock (never guessed; surfaced for human reconciliation).
' Synced ledger rows are re-flipped on the Sheet only (never re-applied). NoMatch ledger rows are
' cleared when the Sheet is Pending again (#124), then the normal apply path re-runs. Finally mark
' every pulled row on the Sheet with the status the ledger now holds ("Synced" or "NoMatch").
'
' StockInNursery and the *ForSale flags are never touched by any path -- only PotsInNursery/
' TubesInNursery/MiscInNursery move, and only on the deduct path.
'
' Resilience: a failed POST or parse just Exits; nothing is half-applied and the next run retries. A row
' whose ledger write fails is simply left Pending and retried next run (one bad row never aborts the
' batch). The caller (SyncPlants) swallows any error this raises so sales-in can never block the push.
Private Sub ApplyPendingSales_(ByVal url As String, ByVal secret As String)
    Dim db As DAO.Database
    Dim body As String, payload As String
    Dim sales As Collection, marks As Collection, row As Variant
    Dim i As Long
    Dim receipt As String, accession As String, unit As String, plantName As String, ledStatus As String
    Dim itemSeq As Long, qty As Long

    Set db = CurrentDb
    EnsureLedger_ db                       ' auto-create tblAppliedSales on first run

    payload = "{""action"":""pendingSales"",""secret"":""" & JsonEscape(secret) & """}"
    If Not PostJsonResponse(url, payload, body) Then Exit Sub   ' transient failure -> retry next run
    Set sales = ParsePendingSales_(body)
    If sales.Count = 0 Then Exit Sub

    Set marks = New Collection
    For i = 1 To sales.Count
        row = sales.Item(i)
        receipt = CStr(row(0))
        itemSeq = row(1)
        accession = CStr(row(2))
        qty = row(3)
        unit = LCase$(Trim$(CStr(row(4))))
        plantName = CStr(row(5))

        ledStatus = LedgerStatus_(db, receipt, itemSeq)
        If ledStatus = "NoMatch" Then
            ' Operator reset Sheet to Pending: drop sticky NoMatch and re-apply (#124).
            If LedgerDeleteNoMatch_(db, receipt, itemSeq) Then ledStatus = ""
            ' Delete failed -> keep NoMatch and re-flip below (retry next run).
        End If
        If Len(ledStatus) > 0 Then
            ' Synced: re-flip the Sheet only (a prior markSalesSynced may have failed); NEVER re-apply.
            ' If the prior mark failed after a Synced deduct, also retry enrichment when the Sheet
            ' row still needs it — otherwise sync_status recovers but name stays "unknown" forever.
            If ledStatus = "Synced" And NeedsPlantEnrichment_(plantName) Then
                marks.Add MarkJson_(receipt, itemSeq, ledStatus, LookupSpeciesFields_(db, accession))
            Else
                marks.Add MarkJson_(receipt, itemSeq, ledStatus)
            End If
        ElseIf Not IsSellUnit_(unit) Then
            ' Unrecognized or blank unit -> NoMatch, no stock moved (never guessed).
            If ApplyNoMatch_(db, receipt, itemSeq) Then
                marks.Add MarkJson_(receipt, itemSeq, "NoMatch")
            End If
        ElseIf CountBatchMatches_(db, accession) = 1 Then
            ' A recognized unit resolving to EXACTLY ONE batch is deducted and ledgered "Synced".
            ' Species lookup only when the Sheet row still needs enrichment. Skip when name is
            ' already resolved (saves a Batches⋈Species query and keeps the mark payload small).
            ' Blank/missing name (older pendingSales without the field) still looks up — safe under
            ' staggered deploy; Apps Script refuses to overwrite non-unknown rows anyway.
            If ApplyDeduction_(db, receipt, itemSeq, accession, unit, qty) Then
                If NeedsPlantEnrichment_(plantName) Then
                    marks.Add MarkJson_(receipt, itemSeq, "Synced", LookupSpeciesFields_(db, accession))
                Else
                    marks.Add MarkJson_(receipt, itemSeq, "Synced")
                End If
            End If
            ' transaction failed -> not ledgered, left Pending, retried next run
        Else
            ' No batch match (unknown/typo/deleted batch) or an ambiguous (>1) match -> NoMatch, no
            ' stock moved; ambiguity is surfaced for a human, not silently resolved.
            If ApplyNoMatch_(db, receipt, itemSeq) Then
                marks.Add MarkJson_(receipt, itemSeq, "NoMatch")
            End If
        End If
    Next i

    If marks.Count > 0 Then
        Dim arr() As String
        ReDim arr(0 To marks.Count - 1)
        For i = 1 To marks.Count
            arr(i - 1) = marks.Item(i)
        Next i
        payload = "{""action"":""markSalesSynced""," & _
                  """secret"":""" & JsonEscape(secret) & """," & _
                  """keys"":[" & Join(arr, ",") & "]}"
        ' A failed flip is tolerated: the ledger already blocks re-deduction, so next run just re-flips.
        PostJson url, payload
    End If
End Sub

' ============================================================================
'  Culls-in (reverse sync): Pending Culls rows -> Access stock decrement
' ============================================================================

' Pull every "Pending" Culls row from the Sheet and route each one to a terminal state.
' Same resilience/idempotency pattern as ApplyPendingSales_, but:
'   * ledger keyed on cull_id (not receipt/item_seq)
'   * ComputeCullDeduction_ (single-type clamp, NO misc->pots overflow)
'   * Notes = "Stock plant" -> ledger "StockPlant", no stock moved (#28)
' NoMatch ledger rows are cleared on Pending retry (#124); Synced/StockPlant re-flip only.
Private Sub ApplyPendingCulls_(ByVal url As String, ByVal secret As String)
    Dim db As DAO.Database
    Dim body As String, payload As String
    Dim culls As Collection, marks As Collection, row As Variant
    Dim i As Long
    Dim cullId As String, accession As String, unit As String, notes As String
    Dim plantName As String, ledStatus As String
    Dim qty As Long

    Set db = CurrentDb
    EnsureCullLedger_ db

    payload = "{""action"":""pendingCulls"",""secret"":""" & JsonEscape(secret) & """}"
    If Not PostJsonResponse(url, payload, body) Then Exit Sub
    Set culls = ParsePendingCulls_(body)
    If culls.Count = 0 Then Exit Sub

    Set marks = New Collection
    For i = 1 To culls.Count
        row = culls.Item(i)
        cullId = CStr(row(0))
        accession = CStr(row(1))
        qty = row(2)
        unit = LCase$(Trim$(CStr(row(3))))
        notes = CStr(row(4))
        plantName = CStr(row(5))

        ledStatus = CullLedgerStatus_(db, cullId)
        If ledStatus = "NoMatch" Then
            If CullLedgerDeleteNoMatch_(db, cullId) Then ledStatus = ""
        End If
        If Len(ledStatus) > 0 Then
            ' Synced/StockPlant: re-flip only. Enrichment retry when Synced and name still unknown.
            If ledStatus = "Synced" And NeedsPlantEnrichment_(plantName) Then
                marks.Add CullMarkJson_(cullId, ledStatus, LookupSpeciesFields_(db, accession))
            Else
                marks.Add CullMarkJson_(cullId, ledStatus)
            End If
        ElseIf IsStockPlantCull_(notes, unit) Then
            If ApplyCullStockPlant_(db, cullId) Then
                marks.Add CullMarkJson_(cullId, "StockPlant")
            End If
        ElseIf Not IsSellUnit_(unit) Then
            If ApplyCullNoMatch_(db, cullId) Then
                marks.Add CullMarkJson_(cullId, "NoMatch")
            End If
        ElseIf CountBatchMatches_(db, accession) = 1 Then
            ' Species lookup only when the Sheet row still needs enrichment (same gate as sales-in).
            If ApplyCullDeduction_(db, cullId, accession, unit, qty) Then
                If NeedsPlantEnrichment_(plantName) Then
                    marks.Add CullMarkJson_(cullId, "Synced", LookupSpeciesFields_(db, accession))
                Else
                    marks.Add CullMarkJson_(cullId, "Synced")
                End If
            End If
        Else
            If ApplyCullNoMatch_(db, cullId) Then
                marks.Add CullMarkJson_(cullId, "NoMatch")
            End If
        End If
    Next i

    If marks.Count > 0 Then
        Dim arr() As String
        ReDim arr(0 To marks.Count - 1)
        For i = 1 To marks.Count
            arr(i - 1) = marks.Item(i)
        Next i
        payload = "{""action"":""markCullsSynced""," & _
                  """secret"":""" & JsonEscape(secret) & """," & _
                  """keys"":[" & Join(arr, ",") & "]}"
        PostJson url, payload
    End If
End Sub

' Decrement ONLY the cull unit's stock count for the single matching batch AND insert the cull ledger
' row, in ONE DAO transaction. Uses ComputeCullDeduction_ (no misc->pots overflow). StockInNursery and
' the *ForSale flags are never touched.
Private Function ApplyCullDeduction_(ByRef db As DAO.Database, _
                                     ByVal cullId As String, ByVal accession As String, _
                                     ByVal unit As String, ByVal qty As Long) As Boolean
    Dim ws As DAO.Workspace
    Dim rs As DAO.Recordset
    Dim inTrans As Boolean
    Dim p As Long, t As Long, m As Long

    On Error GoTo Fail
    Set ws = DBEngine.Workspaces(0)
    ws.BeginTrans
    inTrans = True

    Set rs = OpenBatchByAccession_(db, accession, True)
    If rs.EOF Then Err.Raise vbObjectError, , "batch vanished"

    p = Nz(rs![PotsInNursery], 0)
    t = Nz(rs![TubesInNursery], 0)
    m = Nz(rs![MiscInNursery], 0)
    ComputeCullDeduction_ unit, qty, p, t, m

    rs.Edit
    rs![PotsInNursery] = p
    rs![TubesInNursery] = t
    rs![MiscInNursery] = m
    rs.Update
    rs.Close
    Set rs = Nothing

    CullLedgerInsert_ db, cullId, "Synced"

    ws.CommitTrans
    inTrans = False
    ApplyCullDeduction_ = True
    Exit Function
Fail:
    If Not rs Is Nothing Then
        On Error Resume Next
        rs.Close
        On Error GoTo 0
    End If
    If inTrans Then ws.Rollback
    ApplyCullDeduction_ = False
End Function

' Record an unactionable cull row in the ledger as "NoMatch" — no stock moved.
Private Function ApplyCullNoMatch_(ByRef db As DAO.Database, ByVal cullId As String) As Boolean
    On Error GoTo Fail
    CullLedgerInsert_ db, cullId, "NoMatch"
    ApplyCullNoMatch_ = True
    Exit Function
Fail:
    ApplyCullNoMatch_ = False
End Function

' Record a stock-plant cull (Notes = "Stock plant") — no stock moved, StockInNursery untouched.
Private Function ApplyCullStockPlant_(ByRef db As DAO.Database, ByVal cullId As String) As Boolean
    On Error GoTo Fail
    CullLedgerInsert_ db, cullId, "StockPlant"
    ApplyCullStockPlant_ = True
    Exit Function
Fail:
    ApplyCullStockPlant_ = False
End Function

' Pure cull deduction (#28): subtract qty ONLY from the named container, clamped at zero.
' Unlike ComputeDeduction_, misc oversell does NOT draw from pots.
Private Sub ComputeCullDeduction_(ByVal unit As String, ByVal qty As Long, _
                                  ByRef p As Long, ByRef t As Long, ByRef m As Long)
    Select Case unit
        Case "pots", "pot"
            p = ClampSub_(p, qty)
        Case "tubes", "tube"
            t = ClampSub_(t, qty)
        Case "misc"
            m = ClampSub_(m, qty)
    End Select
End Sub

' True when notes + unit identify a stock-plant cull per #28 (Pot + Notes = "Stock plant").
Private Function IsStockPlantCull_(ByVal notes As String, ByVal unit As String) As Boolean
    IsStockPlantCull_ = (LCase$(Trim$(notes)) = "stock plant") And _
                          (LCase$(Trim$(unit)) = "pots" Or LCase$(Trim$(unit)) = "pot")
End Function

Private Sub EnsureCullLedger_(ByRef db As DAO.Database)
    Dim tdf As DAO.TableDef
    On Error Resume Next
    Set tdf = db.TableDefs(CULL_LEDGER_NAME)
    On Error GoTo 0
    If Not (tdf Is Nothing) Then Exit Sub
    db.Execute _
        "CREATE TABLE " & CULL_LEDGER_NAME & " (" & _
        "[cull_id] TEXT(255) NOT NULL, " & _
        "[status] TEXT(50), " & _
        "[applied_at] DATETIME, " & _
        "CONSTRAINT PrimaryKey PRIMARY KEY ([cull_id]));", dbFailOnError
End Sub

Private Function CullLedgerStatus_(ByRef db As DAO.Database, ByVal cullId As String) As String
    Dim qd As DAO.QueryDef, rs As DAO.Recordset
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "SELECT [status] FROM " & CULL_LEDGER_NAME & " WHERE [cull_id]=[pId];")
    qd.Parameters("pId").Value = cullId
    Set rs = qd.OpenRecordset(dbOpenSnapshot)
    If rs.EOF Then
        CullLedgerStatus_ = ""
    Else
        CullLedgerStatus_ = Nz(rs!Status, "Synced")
    End If
    rs.Close
    Set rs = Nothing
End Function

Private Sub CullLedgerInsert_(ByRef db As DAO.Database, ByVal cullId As String, ByVal status As String)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ), pStatus Text ( 50 ), pAt DateTime; " & _
        "INSERT INTO " & CULL_LEDGER_NAME & " ([cull_id], [status], [applied_at]) " & _
        "VALUES ([pId], [pStatus], [pAt]);")
    qd.Parameters("pId").Value = cullId
    qd.Parameters("pStatus").Value = status
    qd.Parameters("pAt").Value = Now()
    qd.Execute dbFailOnError
End Sub

' Delete a NoMatch cull ledger row for Pending retry (#124). Status='NoMatch' only.
' Returns True if deleted (or already absent); False on error so the caller can re-flip.
Private Function CullLedgerDeleteNoMatch_(ByRef db As DAO.Database, ByVal cullId As String) As Boolean
    Dim qd As DAO.QueryDef
    On Error GoTo Fail
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "DELETE FROM " & CULL_LEDGER_NAME & _
        " WHERE [cull_id]=[pId] AND [status]='NoMatch';")
    qd.Parameters("pId").Value = cullId
    qd.Execute dbFailOnError
    CullLedgerDeleteNoMatch_ = True
    Exit Function
Fail:
    CullLedgerDeleteNoMatch_ = False
End Function

Private Function CullMarkJson_(ByVal cullId As String, ByVal status As String, _
                               Optional ByVal enrich As Variant) As String
    CullMarkJson_ = "{""cull_id"":""" & JsonEscape(cullId) & """," & _
                    """status"":""" & JsonEscape(status) & """" & _
                    PlantEnrichJsonSuffix_(enrich) & "}"
End Function

Private Function ParsePendingCulls_(ByVal body As String) As Collection
    Dim result As New Collection
    Dim p As Long, q As Long, inner As String
    Dim re As Object, matches As Object, obj As String, i As Long

    p = InStr(1, body, """culls"":[")
    If p = 0 Then GoTo Done
    p = p + Len("""culls"":[")
    q = InStr(p, body, "]")
    If q = 0 Then GoTo Done
    inner = Mid$(body, p, q - p)

    Set re = CreateObject("VBScript.RegExp")
    re.Global = True
    re.Pattern = "\{[^{}]*\}"
    Set matches = re.Execute(inner)
    For i = 0 To matches.Count - 1
        obj = matches.Item(i).Value
        result.Add Array( _
            JsonStr_(obj, "cull_id"), _
            JsonStr_(obj, "accession"), _
            CLng(Val(JsonNum_(obj, "qty"))), _
            JsonStr_(obj, "unit"), _
            JsonStr_(obj, "notes"), _
            JsonStr_(obj, "name"))
    Next i
Done:
    Set ParsePendingCulls_ = result
End Function

' ============================================================================
'  Print labels-in (reverse sync): Pending PrintQueue rows -> Access PrintQueue + Batches
' ============================================================================

' Pull every "Pending" PrintQueue Sheet row and apply each one to Access:
'   * Insert PrintQueue (Ac No, Copies, DateQueued from phone confirm time)
'   * Update Batches print tracking: NoPrinted += Copies, NoLastPrinted = Copies,
'     LabelsLastPrinted = queued date
'   * Ledger by queue_id so Synced retries never double-insert / double-update
' Synced ledger ids are re-flipped on the Sheet only. NoMatch ledger ids are cleared when
' Pending again (#124), then the normal apply path re-runs.
Private Sub ApplyPendingPrintLabels_(ByVal url As String, ByVal secret As String)
    Dim db As DAO.Database
    Dim body As String, payload As String
    Dim labels As Collection, marks As Collection, row As Variant
    Dim i As Long
    Dim queueId As String, accession As String, queuedDate As String
    Dim copies As Long
    Dim ledStatus As String

    Set db = CurrentDb
    EnsurePrintLedger_ db

    payload = "{""action"":""pendingPrintLabels"",""secret"":""" & JsonEscape(secret) & """}"
    If Not PostJsonResponse(url, payload, body) Then Exit Sub
    Set labels = ParsePendingPrintLabels_(body)
    If labels.Count = 0 Then Exit Sub

    Set marks = New Collection
    For i = 1 To labels.Count
        row = labels.Item(i)
        queueId = CStr(row(0))
        queuedDate = CStr(row(1))
        accession = CStr(row(2))
        copies = row(3)

        ledStatus = PrintLedgerStatus_(db, queueId)
        If ledStatus = "NoMatch" Then
            If PrintLedgerDeleteNoMatch_(db, queueId) Then ledStatus = ""
        End If
        If Len(ledStatus) > 0 Then
            marks.Add PrintMarkJson_(queueId, ledStatus)
        ElseIf CountBatchMatches_(db, accession) = 1 Then
            If ApplyPrintLabel_(db, queueId, accession, copies, queuedDate) Then
                marks.Add PrintMarkJson_(queueId, "Synced")
            End If
        Else
            If ApplyPrintNoMatch_(db, queueId) Then
                marks.Add PrintMarkJson_(queueId, "NoMatch")
            End If
        End If
    Next i

    If marks.Count > 0 Then
        Dim arr() As String
        ReDim arr(0 To marks.Count - 1)
        For i = 1 To marks.Count
            arr(i - 1) = marks.Item(i)
        Next i
        payload = "{""action"":""markPrintLabelsSynced""," & _
                  """secret"":""" & JsonEscape(secret) & """," & _
                  """keys"":[" & Join(arr, ",") & "]}"
        PostJson url, payload
    End If
End Sub

' Insert PrintQueue row + update Batches print-tracking fields + ledger, in ONE DAO transaction.
Private Function ApplyPrintLabel_(ByRef db As DAO.Database, _
                                  ByVal queueId As String, ByVal accession As String, _
                                  ByVal copies As Long, ByVal queuedDateIso As String) As Boolean
    Dim ws As DAO.Workspace
    Dim rs As DAO.Recordset
    Dim qd As DAO.QueryDef
    Dim inTrans As Boolean
    Dim queuedAt As Date
    Dim printed As Long

    On Error GoTo Fail
    Set ws = DBEngine.Workspaces(0)
    ws.BeginTrans
    inTrans = True

    queuedAt = ParseQueuedDate_(queuedDateIso)
    If copies < 1 Then Err.Raise vbObjectError, , "invalid copies"

    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pAc Number, pCopies Number, pAt DateTime; " & _
        "INSERT INTO [PrintQueue] ([Ac No], [Copies], [DateQueued]) " & _
        "VALUES ([pAc], [pCopies], [pAt]);")
    qd.Parameters("pAc").Value = CDbl(Val(accession))
    qd.Parameters("pCopies").Value = copies
    qd.Parameters("pAt").Value = queuedAt
    qd.Execute dbFailOnError
    Set qd = Nothing

    Set rs = OpenBatchByAccession_(db, accession, True)
    If rs.EOF Then Err.Raise vbObjectError, , "batch vanished"

    printed = Nz(rs![NoPrinted], 0)
    rs.Edit
    rs![NoPrinted] = printed + copies
    rs![NoLastPrinted] = copies
    rs![LabelsLastPrinted] = queuedAt
    rs.Update
    rs.Close
    Set rs = Nothing

    PrintLedgerInsert_ db, queueId, "Synced"

    ws.CommitTrans
    inTrans = False
    ApplyPrintLabel_ = True
    Exit Function
Fail:
    If Not rs Is Nothing Then
        On Error Resume Next
        rs.Close
        On Error GoTo 0
    End If
    If inTrans Then ws.Rollback
    ApplyPrintLabel_ = False
End Function

Private Function ApplyPrintNoMatch_(ByRef db As DAO.Database, ByVal queueId As String) As Boolean
    On Error GoTo Fail
    PrintLedgerInsert_ db, queueId, "NoMatch"
    ApplyPrintNoMatch_ = True
    Exit Function
Fail:
    ApplyPrintNoMatch_ = False
End Function

' Parse phone confirm ISO local datetime ("2026-07-01T12:00" / "...:00") into a Date.
' Falls back to Now() when blank or unparseable so a bad date never blocks the queue.
Private Function ParseQueuedDate_(ByVal iso As String) As Date
    Dim s As String
    s = Trim$(iso)
    If Len(s) = 0 Then
        ParseQueuedDate_ = Now()
        Exit Function
    End If
    s = Replace(s, "T", " ")
    On Error Resume Next
    ParseQueuedDate_ = CDate(s)
    If Err.Number <> 0 Then
        Err.Clear
        ParseQueuedDate_ = Now()
    End If
    On Error GoTo 0
End Function

Private Sub EnsurePrintLedger_(ByRef db As DAO.Database)
    Dim tdf As DAO.TableDef
    On Error Resume Next
    Set tdf = db.TableDefs(PRINT_LEDGER_NAME)
    On Error GoTo 0
    If Not (tdf Is Nothing) Then Exit Sub
    db.Execute _
        "CREATE TABLE " & PRINT_LEDGER_NAME & " (" & _
        "[queue_id] TEXT(255) NOT NULL, " & _
        "[status] TEXT(50), " & _
        "[applied_at] DATETIME, " & _
        "CONSTRAINT PrimaryKey PRIMARY KEY ([queue_id]));", dbFailOnError
End Sub

Private Function PrintLedgerStatus_(ByRef db As DAO.Database, ByVal queueId As String) As String
    Dim qd As DAO.QueryDef, rs As DAO.Recordset
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "SELECT [status] FROM " & PRINT_LEDGER_NAME & " WHERE [queue_id]=[pId];")
    qd.Parameters("pId").Value = queueId
    Set rs = qd.OpenRecordset(dbOpenSnapshot)
    If rs.EOF Then
        PrintLedgerStatus_ = ""
    Else
        PrintLedgerStatus_ = Nz(rs!Status, "Synced")
    End If
    rs.Close
    Set rs = Nothing
End Function

Private Sub PrintLedgerInsert_(ByRef db As DAO.Database, ByVal queueId As String, ByVal status As String)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ), pStatus Text ( 50 ), pAt DateTime; " & _
        "INSERT INTO " & PRINT_LEDGER_NAME & " ([queue_id], [status], [applied_at]) " & _
        "VALUES ([pId], [pStatus], [pAt]);")
    qd.Parameters("pId").Value = queueId
    qd.Parameters("pStatus").Value = status
    qd.Parameters("pAt").Value = Now()
    qd.Execute dbFailOnError
End Sub

' Delete a NoMatch print-label ledger row for Pending retry (#124). Status='NoMatch' only.
Private Function PrintLedgerDeleteNoMatch_(ByRef db As DAO.Database, ByVal queueId As String) As Boolean
    Dim qd As DAO.QueryDef
    On Error GoTo Fail
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "DELETE FROM " & PRINT_LEDGER_NAME & _
        " WHERE [queue_id]=[pId] AND [status]='NoMatch';")
    qd.Parameters("pId").Value = queueId
    qd.Execute dbFailOnError
    PrintLedgerDeleteNoMatch_ = True
    Exit Function
Fail:
    PrintLedgerDeleteNoMatch_ = False
End Function

Private Function PrintMarkJson_(ByVal queueId As String, ByVal status As String) As String
    PrintMarkJson_ = "{""queue_id"":""" & JsonEscape(queueId) & """," & _
                     """status"":""" & JsonEscape(status) & """}"
End Function

Private Function ParsePendingPrintLabels_(ByVal body As String) As Collection
    Dim result As New Collection
    Dim p As Long, q As Long, inner As String
    Dim re As Object, matches As Object, obj As String, i As Long

    p = InStr(1, body, """printLabels"":[")
    If p = 0 Then GoTo Done
    p = p + Len("""printLabels"":[")
    q = InStr(p, body, "]")
    If q = 0 Then GoTo Done
    inner = Mid$(body, p, q - p)

    Set re = CreateObject("VBScript.RegExp")
    re.Global = True
    re.Pattern = "\{[^{}]*\}"
    Set matches = re.Execute(inner)
    For i = 0 To matches.Count - 1
        obj = matches.Item(i).Value
        result.Add Array( _
            JsonStr_(obj, "queue_id"), _
            JsonStr_(obj, "date"), _
            JsonStr_(obj, "accession"), _
            CLng(Val(JsonNum_(obj, "copies"))))
    Next i
Done:
    Set ParsePendingPrintLabels_ = result
End Function

' ---- Phase 1d: repots-in (absolute Batches stock + ForSale flags) -------------------------------
' Pull Pending Repots rows, SET Tubes/Pots/Misc/StockInNursery and the three *ForSale flags to the
' row's after-counts (absolute, not relative), ledger by repot_id, then mark the Sheet. Synced
' ledger ids are re-flipped only (never re-applied). NoMatch ledger ids are cleared when Pending
' again (#124), then the normal apply path re-runs. Non-matching accessions are ledgered and
' marked NoMatch with no stock write — same convention as sales/culls/print labels.
Private Sub ApplyPendingRepots_(ByVal url As String, ByVal secret As String)
    Dim db As DAO.Database
    Dim body As String, payload As String
    Dim repots As Collection, marks As Collection, row As Variant
    Dim i As Long
    Dim repotId As String, accession As String
    Dim tubes As Long, pots As Long, misc As Long, stock As Long
    Dim tubesFs As Boolean, potsFs As Boolean, miscFs As Boolean
    Dim ledStatus As String

    Set db = CurrentDb
    EnsureRepotLedger_ db

    payload = "{""action"":""pendingRepots"",""secret"":""" & JsonEscape(secret) & """}"
    If Not PostJsonResponse(url, payload, body) Then Exit Sub
    Set repots = ParsePendingRepots_(body)
    If repots.Count = 0 Then Exit Sub

    Set marks = New Collection
    For i = 1 To repots.Count
        row = repots.Item(i)
        repotId = CStr(row(0))
        accession = CStr(row(1))
        tubes = row(2)
        pots = row(3)
        misc = row(4)
        stock = row(5)
        tubesFs = row(6)
        potsFs = row(7)
        miscFs = row(8)

        ledStatus = RepotLedgerStatus_(db, repotId)
        If ledStatus = "NoMatch" Then
            If RepotLedgerDeleteNoMatch_(db, repotId) Then ledStatus = ""
        End If
        If Len(ledStatus) > 0 Then
            marks.Add RepotMarkJson_(repotId, ledStatus)
        ElseIf CountBatchMatches_(db, accession) = 1 Then
            If ApplyRepotAbsolute_(db, repotId, accession, tubes, pots, misc, stock, _
                                   tubesFs, potsFs, miscFs) Then
                marks.Add RepotMarkJson_(repotId, "Synced")
            End If
        Else
            If ApplyRepotNoMatch_(db, repotId) Then
                marks.Add RepotMarkJson_(repotId, "NoMatch")
            End If
        End If
    Next i

    If marks.Count > 0 Then
        Dim arr() As String
        ReDim arr(0 To marks.Count - 1)
        For i = 1 To marks.Count
            arr(i - 1) = marks.Item(i)
        Next i
        payload = "{""action"":""markRepotsSynced""," & _
                  """secret"":""" & JsonEscape(secret) & """," & _
                  """keys"":[" & Join(arr, ",") & "]}"
        PostJson url, payload
    End If
End Sub

' SET absolute T/P/M/Stock counts + three *ForSale flags on the matching batch AND insert the ledger
' row, in ONE DAO transaction. Returns True only if both committed; on any error rolls back so the
' row stays Pending for the next run. Caller has already verified exactly one batch matches.
Private Function ApplyRepotAbsolute_(ByRef db As DAO.Database, _
                                     ByVal repotId As String, ByVal accession As String, _
                                     ByVal tubes As Long, ByVal pots As Long, _
                                     ByVal misc As Long, ByVal stock As Long, _
                                     ByVal tubesFs As Boolean, ByVal potsFs As Boolean, _
                                     ByVal miscFs As Boolean) As Boolean
    Dim ws As DAO.Workspace
    Dim rs As DAO.Recordset
    Dim inTrans As Boolean

    On Error GoTo Fail
    Set ws = DBEngine.Workspaces(0)
    ws.BeginTrans
    inTrans = True

    Set rs = OpenBatchByAccession_(db, accession, True)
    If rs.EOF Then Err.Raise vbObjectError, , "batch vanished"

    rs.Edit
    rs![TubesInNursery] = tubes
    rs![PotsInNursery] = pots
    rs![MiscInNursery] = misc
    rs![StockInNursery] = stock
    rs![TubesForSale] = tubesFs
    rs![PotsForSale] = potsFs
    rs![MiscForSale] = miscFs
    rs.Update
    rs.Close
    Set rs = Nothing

    RepotLedgerInsert_ db, repotId, "Synced"

    ws.CommitTrans
    inTrans = False
    ApplyRepotAbsolute_ = True
    Exit Function
Fail:
    If Not rs Is Nothing Then
        On Error Resume Next
        rs.Close
        On Error GoTo 0
    End If
    If inTrans Then ws.Rollback
    ApplyRepotAbsolute_ = False
End Function

Private Function ApplyRepotNoMatch_(ByRef db As DAO.Database, ByVal repotId As String) As Boolean
    On Error GoTo Fail
    RepotLedgerInsert_ db, repotId, "NoMatch"
    ApplyRepotNoMatch_ = True
    Exit Function
Fail:
    ApplyRepotNoMatch_ = False
End Function

Private Sub EnsureRepotLedger_(ByRef db As DAO.Database)
    Dim tdf As DAO.TableDef
    On Error Resume Next
    Set tdf = db.TableDefs(REPOT_LEDGER_NAME)
    On Error GoTo 0
    If Not (tdf Is Nothing) Then Exit Sub
    db.Execute _
        "CREATE TABLE " & REPOT_LEDGER_NAME & " (" & _
        "[repot_id] TEXT(255) NOT NULL, " & _
        "[status] TEXT(50), " & _
        "[applied_at] DATETIME, " & _
        "CONSTRAINT PrimaryKey PRIMARY KEY ([repot_id]));", dbFailOnError
End Sub

Private Function RepotLedgerStatus_(ByRef db As DAO.Database, ByVal repotId As String) As String
    Dim qd As DAO.QueryDef, rs As DAO.Recordset
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "SELECT [status] FROM " & REPOT_LEDGER_NAME & " WHERE [repot_id]=[pId];")
    qd.Parameters("pId").Value = repotId
    Set rs = qd.OpenRecordset(dbOpenSnapshot)
    If rs.EOF Then
        RepotLedgerStatus_ = ""
    Else
        RepotLedgerStatus_ = Nz(rs!Status, "Synced")
    End If
    rs.Close
    Set rs = Nothing
End Function

Private Sub RepotLedgerInsert_(ByRef db As DAO.Database, ByVal repotId As String, ByVal status As String)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ), pStatus Text ( 50 ), pAt DateTime; " & _
        "INSERT INTO " & REPOT_LEDGER_NAME & " ([repot_id], [status], [applied_at]) " & _
        "VALUES ([pId], [pStatus], [pAt]);")
    qd.Parameters("pId").Value = repotId
    qd.Parameters("pStatus").Value = status
    qd.Parameters("pAt").Value = Now()
    qd.Execute dbFailOnError
End Sub

' Delete a NoMatch repot ledger row for Pending retry (#124). Status='NoMatch' only.
Private Function RepotLedgerDeleteNoMatch_(ByRef db As DAO.Database, ByVal repotId As String) As Boolean
    Dim qd As DAO.QueryDef
    On Error GoTo Fail
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Text ( 255 ); " & _
        "DELETE FROM " & REPOT_LEDGER_NAME & _
        " WHERE [repot_id]=[pId] AND [status]='NoMatch';")
    qd.Parameters("pId").Value = repotId
    qd.Execute dbFailOnError
    RepotLedgerDeleteNoMatch_ = True
    Exit Function
Fail:
    RepotLedgerDeleteNoMatch_ = False
End Function

Private Function RepotMarkJson_(ByVal repotId As String, ByVal status As String) As String
    RepotMarkJson_ = "{""repot_id"":""" & JsonEscape(repotId) & """," & _
                     """status"":""" & JsonEscape(status) & """}"
End Function

Private Function ParsePendingRepots_(ByVal body As String) As Collection
    Dim result As New Collection
    Dim p As Long, q As Long, inner As String
    Dim re As Object, matches As Object, obj As String, i As Long

    p = InStr(1, body, """repots"":[")
    If p = 0 Then GoTo Done
    p = p + Len("""repots"":[")
    q = InStr(p, body, "]")
    If q = 0 Then GoTo Done
    inner = Mid$(body, p, q - p)

    Set re = CreateObject("VBScript.RegExp")
    re.Global = True
    re.Pattern = "\{[^{}]*\}"
    Set matches = re.Execute(inner)
    For i = 0 To matches.Count - 1
        obj = matches.Item(i).Value
        result.Add Array( _
            JsonStr_(obj, "repot_id"), _
            JsonStr_(obj, "accession"), _
            CLng(Val(JsonNum_(obj, "tubes"))), _
            CLng(Val(JsonNum_(obj, "pots"))), _
            CLng(Val(JsonNum_(obj, "misc"))), _
            CLng(Val(JsonNum_(obj, "stock"))), _
            JsonBool_(obj, "tubes_for_sale"), _
            JsonBool_(obj, "pots_for_sale"), _
            JsonBool_(obj, "misc_for_sale"))
    Next i
Done:
    Set ParsePendingRepots_ = result
End Function

' Decrement the sale unit's stock count(s) for the single matching batch AND insert the ledger row, in
' ONE DAO transaction on Workspaces(0) (which covers the linked Jet back-end). Returns True only if both
' committed; on any error it rolls back and returns False, leaving the row un-applied for the next run.
' Caller has already verified the unit is a sell unit and that exactly one batch matches. The arithmetic
' (including the misc->pots overflow) lives in ComputeDeduction_; only PotsInNursery/TubesInNursery/
' MiscInNursery are written -- StockInNursery and the *ForSale flags are never touched.
Private Function ApplyDeduction_(ByRef db As DAO.Database, _
                                 ByVal receipt As String, ByVal itemSeq As Long, _
                                 ByVal accession As String, ByVal unit As String, _
                                 ByVal qty As Long) As Boolean
    Dim ws As DAO.Workspace
    Dim rs As DAO.Recordset
    Dim inTrans As Boolean
    Dim p As Long, t As Long, m As Long

    On Error GoTo Fail
    Set ws = DBEngine.Workspaces(0)
    ws.BeginTrans
    inTrans = True

    Set rs = OpenBatchByAccession_(db, accession, True)    ' updatable dynaset
    If rs.EOF Then Err.Raise vbObjectError, , "batch vanished"   ' guard: caller checked count=1

    p = Nz(rs![PotsInNursery], 0)
    t = Nz(rs![TubesInNursery], 0)
    m = Nz(rs![MiscInNursery], 0)
    ComputeDeduction_ unit, qty, p, t, m       ' applies the unit's clamp(s) + the misc->pots overflow

    rs.Edit
    rs![PotsInNursery] = p
    rs![TubesInNursery] = t
    rs![MiscInNursery] = m
    rs.Update
    rs.Close
    Set rs = Nothing

    LedgerInsert_ db, receipt, itemSeq, "Synced"

    ws.CommitTrans
    inTrans = False
    ApplyDeduction_ = True
    Exit Function
Fail:
    If Not rs Is Nothing Then
        On Error Resume Next
        rs.Close
        On Error GoTo 0
    End If
    If inTrans Then ws.Rollback
    ApplyDeduction_ = False
End Function

' Record an unactionable row -- no batch match, an ambiguous (>1) match, or an unrecognized/blank unit --
' in the ledger as "NoMatch", moving NO stock. Surfaced for human reconciliation; clearable when the
' operator resets Sheet sync_status to Pending (#124). A single INSERT is atomic, so (unlike
' ApplyDeduction_) it needs no surrounding transaction; nothing here writes Batches at all, so
' StockInNursery and the *ForSale flags are untouched by construction. Returns True only if the ledger
' insert committed; on any error it returns False, leaving the row Pending for the next run so one bad
' row never aborts the batch.
Private Function ApplyNoMatch_(ByRef db As DAO.Database, _
                               ByVal receipt As String, ByVal itemSeq As Long) As Boolean
    On Error GoTo Fail
    LedgerInsert_ db, receipt, itemSeq, "NoMatch"
    ApplyNoMatch_ = True
    Exit Function
Fail:
    ApplyNoMatch_ = False
End Function

' The pure per-row deduction arithmetic from the design (no DB, no I/O), mutating P/T/M byref so the SAME
' code backs both the live recordset update (ApplyDeduction_) and DeductSelfTest. For current counts
' P, T, M and a sale of `qty` `unit`s:
'     pots : P := max(0, P - qty)
'     tubes: T := max(0, T - qty)
'     misc : short := max(0, qty - M);  M := max(0, M - qty);  P := max(0, P - short)
' Misc->pots overflow ONLY: tubes never overflow, pots never overflow, and a misc shortfall that pots
' can't absorb is silently dropped (never negative, no cascade to tubes). An unknown unit moves nothing.
' Row-by-row against live counts equals aggregating per accession (max(0, x-a-b) = max(0, max(0, x-a)-b)
' for non-negative a, b), so applying a day's rows one at a time is order-independent.
Private Sub ComputeDeduction_(ByVal unit As String, ByVal qty As Long, _
                              ByRef p As Long, ByRef t As Long, ByRef m As Long)
    Dim shortfall As Long
    Select Case unit
        Case "pots"
            p = ClampSub_(p, qty)
        Case "tubes"
            t = ClampSub_(t, qty)
        Case "misc"
            shortfall = ClampSub_(qty, m)      ' max(0, qty - M): misc sold beyond MiscInNursery
            m = ClampSub_(m, qty)              ' max(0, M - qty)
            p = ClampSub_(p, shortfall)        ' max(0, P - short): overflow draws down pots, clamped at 0
    End Select
End Sub

' True for the three sale-unit labels the app writes. Anything else (unknown/blank) is routed to NoMatch
' by ApplyPendingSales_ -- never guessed -- so ambiguous data can't silently move stock.
Private Function IsSellUnit_(ByVal unit As String) As Boolean
    IsSellUnit_ = (unit = "pots" Or unit = "tubes" Or unit = "misc")
End Function

' max(0, cur - qty): decrement clamped at zero. A negative qty (shouldn't happen) is treated as 0.
Private Function ClampSub_(ByVal cur As Long, ByVal qty As Long) As Long
    If qty < 0 Then qty = 0
    If cur - qty < 0 Then
        ClampSub_ = 0
    Else
        ClampSub_ = cur - qty
    End If
End Function

' Count Batches rows whose [Ac Number] equals `accession` (>1 is treated as ambiguous upstream).
' [Ac Number] is a NUMBER field, so a non-numeric accession (e.g. a "sell as unknown" line, or a typo)
' can't equal any row: report 0 here so the row is routed to NoMatch -- never querying with a value that
' would raise a type mismatch. A numeric accession is compared numerically against the indexed column
' (see OpenBatchByAccession_); the compare is exact, so no trim/case folding is needed.
Private Function CountBatchMatches_(ByRef db As DAO.Database, ByVal accession As String) As Long
    Dim rs As DAO.Recordset
    If Not IsNumeric(accession) Then
        CountBatchMatches_ = 0
        Exit Function
    End If
    Set rs = OpenBatchByAccession_(db, accession, False)   ' snapshot
    If rs.EOF Then
        CountBatchMatches_ = 0
    Else
        rs.MoveLast
        CountBatchMatches_ = rs.RecordCount
    End If
    rs.Close
    Set rs = Nothing
End Function

' Open the Batches rows matching `accession` by an exact compare on [Ac Number]. That column is a NUMBER
' field, so the accession is bound as a Double parameter and compared numerically -- binding it as Text
' (as an earlier version did) raises "Data type mismatch in criteria expression" (error 3464) against a
' numeric column. The numeric equality can still use the column's index. Callers pass only numeric
' accessions (CountBatchMatches_ routes a non-numeric one to NoMatch first), so CDbl is safe here. A
' parameterised query avoids any quoting/escaping; SELECT Batches.* from a single table keeps the
' dynaset updatable.
Private Function OpenBatchByAccession_(ByRef db As DAO.Database, ByVal accession As String, _
                                       ByVal updatable As Boolean) As DAO.Recordset
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pAcc Double; " & _
        "SELECT Batches.* FROM Batches " & _
        "WHERE Batches.[Ac Number]=[pAcc];")
    qd.Parameters("pAcc").Value = CDbl(accession)
    If updatable Then
        Set OpenBatchByAccession_ = qd.OpenRecordset(dbOpenDynaset)
    Else
        Set OpenBatchByAccession_ = qd.OpenRecordset(dbOpenSnapshot)
    End If
End Function

' Auto-create the ledger table on first run if missing -- mirrors EnsureQueryDef_, so the nursery PC
' needs no manual table setup. PK (receipt, item_seq) makes a double-insert of the same sale impossible.
Private Sub EnsureLedger_(ByRef db As DAO.Database)
    Dim tdf As DAO.TableDef
    On Error Resume Next
    Set tdf = db.TableDefs(LEDGER_NAME)
    On Error GoTo 0
    If Not (tdf Is Nothing) Then Exit Sub
    db.Execute _
        "CREATE TABLE " & LEDGER_NAME & " (" & _
        "[receipt] TEXT(255) NOT NULL, " & _
        "[item_seq] LONG NOT NULL, " & _
        "[status] TEXT(50), " & _
        "[applied_at] DATETIME, " & _
        "CONSTRAINT PrimaryKey PRIMARY KEY ([receipt], [item_seq]));", dbFailOnError
End Sub

' The ledger status recorded for (receipt, item_seq), or "" if the row is not in the ledger (i.e. not
' yet applied). Used to skip re-deduction and to re-flip the Sheet to the status already applied.
Private Function LedgerStatus_(ByRef db As DAO.Database, ByVal receipt As String, _
                               ByVal itemSeq As Long) As String
    Dim qd As DAO.QueryDef, rs As DAO.Recordset
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pR Text ( 255 ), pS Long; " & _
        "SELECT [status] FROM " & LEDGER_NAME & " WHERE [receipt]=[pR] AND [item_seq]=[pS];")
    qd.Parameters("pR").Value = receipt
    qd.Parameters("pS").Value = itemSeq
    Set rs = qd.OpenRecordset(dbOpenSnapshot)
    If rs.EOF Then
        LedgerStatus_ = ""
    Else
        LedgerStatus_ = Nz(rs!Status, "Synced")
    End If
    rs.Close
    Set rs = Nothing
End Function

' Insert one ledger row. Called only inside ApplyDeduction_'s transaction, so it must raise (not
' swallow) on error -- dbFailOnError -- letting the caller roll the whole row back together.
Private Sub LedgerInsert_(ByRef db As DAO.Database, ByVal receipt As String, _
                          ByVal itemSeq As Long, ByVal status As String)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pR Text ( 255 ), pS Long, pStatus Text ( 50 ), pAt DateTime; " & _
        "INSERT INTO " & LEDGER_NAME & " ([receipt], [item_seq], [status], [applied_at]) " & _
        "VALUES ([pR], [pS], [pStatus], [pAt]);")
    qd.Parameters("pR").Value = receipt
    qd.Parameters("pS").Value = itemSeq
    qd.Parameters("pStatus").Value = status
    qd.Parameters("pAt").Value = Now()
    qd.Execute dbFailOnError
End Sub

' Delete a NoMatch ledger row so a Pending Sheet retry can re-apply (#124). Constrained to status=
' NoMatch so a Synced row can never be wiped (double-deduct risk). Returns True on success (including
' zero rows deleted); False on error so the caller keeps NoMatch and re-flips / retries next run.
Private Function LedgerDeleteNoMatch_(ByRef db As DAO.Database, ByVal receipt As String, _
                                      ByVal itemSeq As Long) As Boolean
    Dim qd As DAO.QueryDef
    On Error GoTo Fail
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pR Text ( 255 ), pS Long; " & _
        "DELETE FROM " & LEDGER_NAME & _
        " WHERE [receipt]=[pR] AND [item_seq]=[pS] AND [status]='NoMatch';")
    qd.Parameters("pR").Value = receipt
    qd.Parameters("pS").Value = itemSeq
    qd.Execute dbFailOnError
    LedgerDeleteNoMatch_ = True
    Exit Function
Fail:
    LedgerDeleteNoMatch_ = False
End Function

' Build one {"receipt":..,"item_seq":..,"status":..} object for the markSalesSynced keys array.
' Optional enrich is a Variant array from LookupSpeciesFields_: (name, genus, species, cultivar,
' common_name, group). Omitted/Empty -> status-only payload (backward compatible).
Private Function MarkJson_(ByVal receipt As String, ByVal itemSeq As Long, _
                           ByVal status As String, Optional ByVal enrich As Variant) As String
    MarkJson_ = "{""receipt"":""" & JsonEscape(receipt) & """," & _
                """item_seq"":" & itemSeq & "," & _
                """status"":""" & JsonEscape(status) & """" & _
                PlantEnrichJsonSuffix_(enrich) & "}"
End Function

' Compose a display name from Species columns — same rules as parsePlants/composePlantName in shared.js.
Private Function ComposePlantName_(ByVal genus As String, ByVal species As String, _
                                   ByVal cultivar As String, ByVal commonName As String) As String
    Dim base As String, cv As String
    base = Trim$(genus)
    If Len(Trim$(species)) > 0 Then
        If Len(base) > 0 Then base = base & " "
        base = base & Trim$(species)
    End If
    cv = Trim$(cultivar)
    If Len(cv) > 0 Then base = Trim$(base & " '" & cv & "'")
    If Len(base) = 0 Then base = Trim$(commonName)
    ComposePlantName_ = base
End Function

' True when Access should look up Species for this Sheet row: name is the unknown sentinel, or
' blank/missing (older pending* payloads without "name" — still enrich so staggered deploy is safe).
Private Function NeedsPlantEnrichment_(ByVal plantName As String) As Boolean
    Dim n As String
    n = LCase$(Trim$(plantName))
    NeedsPlantEnrichment_ = (Len(n) = 0 Or n = "unknown")
End Function

' Look up plant metadata from Batches joined to Species for a unique numeric accession.
' Returns Empty when absent; otherwise Array(name, genus, species, cultivar, common_name, group).
Private Function LookupSpeciesFields_(ByRef db As DAO.Database, ByVal accession As String) As Variant
    Dim qd As DAO.QueryDef, rs As DAO.Recordset
    Dim genus As String, species As String, cultivar As String
    Dim commonName As String, plantType As String

    If Not IsNumeric(accession) Then
        LookupSpeciesFields_ = Empty
        Exit Function
    End If

    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pAcc Double; " & _
        "SELECT s.[Genus], s.[Species], s.[Cultivar], s.[Common Name], s.[Plant Type] " & _
        "FROM Batches AS b INNER JOIN Species AS s ON b.[Id No] = s.[Id No] " & _
        "WHERE b.[Ac Number]=[pAcc];")
    qd.Parameters("pAcc").Value = CDbl(accession)
    Set rs = qd.OpenRecordset(dbOpenSnapshot)
    If rs.EOF Then
        LookupSpeciesFields_ = Empty
    Else
        genus = Nz(rs![Genus], "")
        species = Nz(rs![Species], "")
        cultivar = Nz(rs![Cultivar], "")
        commonName = Nz(rs![Common Name], "")
        plantType = Nz(rs![Plant Type], "")
        LookupSpeciesFields_ = Array( _
            ComposePlantName_(genus, species, cultivar, commonName), _
            genus, species, cultivar, commonName, plantType)
    End If
    rs.Close
    Set rs = Nothing
End Function

' Append optional plant-field JSON properties from LookupSpeciesFields_ output.
Private Function PlantEnrichJsonSuffix_(Optional ByVal enrich As Variant) As String
    Dim s As String
    If IsMissing(enrich) Or IsEmpty(enrich) Then
        PlantEnrichJsonSuffix_ = ""
        Exit Function
    End If
    s = ""
    If Len(CStr(enrich(0))) > 0 Then s = s & ",""name"":""" & JsonEscape(CStr(enrich(0))) & """"
    If Len(CStr(enrich(1))) > 0 Then s = s & ",""genus"":""" & JsonEscape(CStr(enrich(1))) & """"
    If Len(CStr(enrich(2))) > 0 Then s = s & ",""species"":""" & JsonEscape(CStr(enrich(2))) & """"
    If Len(CStr(enrich(3))) > 0 Then s = s & ",""cultivar"":""" & JsonEscape(CStr(enrich(3))) & """"
    If Len(CStr(enrich(4))) > 0 Then s = s & ",""common_name"":""" & JsonEscape(CStr(enrich(4))) & """"
    If Len(CStr(enrich(5))) > 0 Then s = s & ",""group"":""" & JsonEscape(CStr(enrich(5))) & """"
    PlantEnrichJsonSuffix_ = s
End Function

' Parse the pendingSales response into a Collection of Variant arrays Array(receipt, item_seq,
' accession, qty, unit, name). We control the response shape (Code.gs handlePendingSales_ -> selectPendingSales
' in shared.js), so each element is a FLAT JSON object {"receipt":..,..,"name":..} with no nested braces,
' and the identifiers never contain '{' '}' or ']'. So: slice out the "sales":[ ... ] array text, then
' match each {...} object and pull its fields by name (order-independent). Anything else -> empty.
' Missing "name" (older Apps Script) yields "" — NeedsPlantEnrichment_ still looks up in that case
' so Access can be deployed before Apps Script without losing unknown-row enrichment.
Private Function ParsePendingSales_(ByVal body As String) As Collection
    Dim result As New Collection
    Dim p As Long, q As Long, inner As String
    Dim re As Object, matches As Object, obj As String, i As Long

    p = InStr(1, body, """sales"":[")
    If p = 0 Then GoTo Done
    p = p + Len("""sales"":[")
    q = InStr(p, body, "]")
    If q = 0 Then GoTo Done
    inner = Mid$(body, p, q - p)

    Set re = CreateObject("VBScript.RegExp")
    re.Global = True
    re.Pattern = "\{[^{}]*\}"
    Set matches = re.Execute(inner)
    For i = 0 To matches.Count - 1
        obj = matches.Item(i).Value
        result.Add Array( _
            JsonStr_(obj, "receipt"), _
            CLng(Val(JsonNum_(obj, "item_seq"))), _
            JsonStr_(obj, "accession"), _
            CLng(Val(JsonNum_(obj, "qty"))), _
            JsonStr_(obj, "unit"), _
            JsonStr_(obj, "name"))
    Next i
Done:
    Set ParsePendingSales_ = result
End Function

' Extract a JSON string field "key":"value" from one flat object, unescaping the value. "" if absent.
Private Function JsonStr_(ByVal obj As String, ByVal key As String) As String
    Dim re As Object, m As Object, q As String
    q = Chr$(34)
    Set re = CreateObject("VBScript.RegExp")
    re.Pattern = q & key & q & "\s*:\s*" & q & "((?:[^" & q & "\\]|\\.)*)" & q
    Set m = re.Execute(obj)
    If m.Count = 0 Then
        JsonStr_ = ""
    Else
        JsonStr_ = JsonUnescape_(m.Item(0).SubMatches(0))
    End If
End Function

' Extract a JSON number field "key":value from one flat object, as its raw digits. "0" if absent.
Private Function JsonNum_(ByVal obj As String, ByVal key As String) As String
    Dim re As Object, m As Object, q As String
    q = Chr$(34)
    Set re = CreateObject("VBScript.RegExp")
    re.Pattern = q & key & q & "\s*:\s*(-?[0-9]+(\.[0-9]+)?)"
    Set m = re.Execute(obj)
    If m.Count = 0 Then
        JsonNum_ = "0"
    Else
        JsonNum_ = m.Item(0).SubMatches(0)
    End If
End Function

' Extract a JSON boolean field "key":true|false from one flat object. False if absent/unrecognised.
Private Function JsonBool_(ByVal obj As String, ByVal key As String) As Boolean
    Dim re As Object, m As Object, q As String
    q = Chr$(34)
    Set re = CreateObject("VBScript.RegExp")
    re.IgnoreCase = True
    re.Pattern = q & key & q & "\s*:\s*(true|false)"
    Set m = re.Execute(obj)
    If m.Count = 0 Then
        JsonBool_ = False
    Else
        JsonBool_ = (LCase$(m.Item(0).SubMatches(0)) = "true")
    End If
End Function

' Reverse the JSON string escapes that JsonEscape (and JSON.stringify) can emit: \" \\ \/ \n \r \t \uXXXX.
Private Function JsonUnescape_(ByVal s As String) As String
    Dim out As String, i As Long, c As String, nxt As String
    i = 1
    Do While i <= Len(s)
        c = Mid$(s, i, 1)
        If c = "\" And i < Len(s) Then
            nxt = Mid$(s, i + 1, 1)
            Select Case nxt
                Case """": out = out & """": i = i + 2
                Case "\": out = out & "\": i = i + 2
                Case "/": out = out & "/": i = i + 2
                Case "n": out = out & vbLf: i = i + 2
                Case "r": out = out & vbCr: i = i + 2
                Case "t": out = out & vbTab: i = i + 2
                Case "u"
                    If i + 5 <= Len(s) Then
                        out = out & ChrW$(CLng("&H" & Mid$(s, i + 2, 4)))
                        i = i + 6
                    Else
                        out = out & c: i = i + 1
                    End If
                Case Else
                    out = out & nxt: i = i + 2
            End Select
        Else
            out = out & c
            i = i + 1
        End If
    Loop
    JsonUnescape_ = out
End Function

' Create the export query if missing, and keep its SQL in sync with PLANTS_SQL on every run. PLANTS_SQL
' is the single source of truth for the export columns, so a redeploy that changes the columns must
' refresh the stored query -- otherwise the nursery PC keeps exporting the OLD column set and the
' Sheet mirror silently diverges. (Setting .SQL each run is cheap and overwrites any manual edit to
' the saved query, by design.) Lets the nursery PC deploy with no manual query step.
Private Sub EnsureQueryDef_()
    Dim db As DAO.Database, qd As DAO.QueryDef
    Set db = CurrentDb
    On Error Resume Next
    Set qd = db.QueryDefs(QUERY_NAME)
    On Error GoTo 0
    If qd Is Nothing Then
        db.CreateQueryDef QUERY_NAME, PLANTS_SQL
    Else
        qd.SQL = PLANTS_SQL
    End If
    Set qd = Nothing
    Set db = Nothing
End Sub

' Auto-create tblPlantBucketHashes on first run: stores the last successfully uploaded hash for
' each 500-accession bucket so subsequent launches / "Sync now" runs skip unchanged buckets.
Private Sub EnsureBucketHashTable_(ByRef db As DAO.Database)
    Dim tdf As DAO.TableDef
    On Error Resume Next
    Set tdf = db.TableDefs(BUCKET_HASH_TABLE)
    On Error GoTo 0
    If Not (tdf Is Nothing) Then Exit Sub
    db.Execute _
        "CREATE TABLE " & BUCKET_HASH_TABLE & " (" & _
        "[bucket_id] LONG NOT NULL, " & _
        "[hash] TEXT(50), " & _
        "[synced_at] DATETIME, " & _
        "CONSTRAINT PrimaryKey PRIMARY KEY ([bucket_id]));", dbFailOnError
End Sub

Private Sub LoadBucketHashes_(ByRef db As DAO.Database, _
                              ByRef hashes As Collection, ByRef ids As Collection)
    Dim rs As DAO.Recordset
    Set hashes = New Collection
    Set ids = New Collection
    Set rs = db.OpenRecordset( _
        "SELECT [bucket_id], [hash] FROM " & BUCKET_HASH_TABLE & " ORDER BY [bucket_id];", _
        dbOpenSnapshot)
    Do While Not rs.EOF
        ids.Add CLng(rs![bucket_id])
        hashes.Add CStr(Nz(rs![hash], "")), CStr(CLng(rs![bucket_id]))
        rs.MoveNext
    Loop
    rs.Close
    Set rs = Nothing
End Sub

Private Sub SaveBucketHash_(ByRef db As DAO.Database, ByVal bucketId As Long, ByVal hash As String)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Long, pHash Text ( 50 ), pAt DateTime; " & _
        "UPDATE " & BUCKET_HASH_TABLE & " SET [hash]=[pHash], [synced_at]=[pAt] " & _
        "WHERE [bucket_id]=[pId];")
    qd.Parameters("pId").Value = bucketId
    qd.Parameters("pHash").Value = hash
    qd.Parameters("pAt").Value = Now()
    qd.Execute dbFailOnError
    If qd.RecordsAffected = 0 Then
        Set qd = db.CreateQueryDef("", _
            "PARAMETERS pId Long, pHash Text ( 50 ), pAt DateTime; " & _
            "INSERT INTO " & BUCKET_HASH_TABLE & " ([bucket_id], [hash], [synced_at]) " & _
            "VALUES ([pId], [pHash], [pAt]);")
        qd.Parameters("pId").Value = bucketId
        qd.Parameters("pHash").Value = hash
        qd.Parameters("pAt").Value = Now()
        qd.Execute dbFailOnError
    End If
End Sub

Private Sub DeleteBucketHash_(ByRef db As DAO.Database, ByVal bucketId As Long)
    Dim qd As DAO.QueryDef
    Set qd = db.CreateQueryDef("", _
        "PARAMETERS pId Long; " & _
        "DELETE FROM " & BUCKET_HASH_TABLE & " WHERE [bucket_id]=[pId];")
    qd.Parameters("pId").Value = bucketId
    qd.Execute dbFailOnError
End Sub

Private Function LookupCollection_(ByRef col As Collection, ByVal key As String) As String
    On Error Resume Next
    LookupCollection_ = CStr(col.Item(key))
    If Err.Number <> 0 Then
        Err.Clear
        LookupCollection_ = ""
    End If
    On Error GoTo 0
End Function

' Single-pass scan of qryPlantsExport (ordered by Ac Number), grouping into fixed 500-accession
' buckets, hashing raw values in memory, and POSTing syncPlantsChunk ONLY for buckets whose hash
' changed since the last successful upload. Aborts remaining buckets on the first failed POST so
' an offline PC never stalls across dozens of timeouts; already-uploaded buckets are saved and
' skipped on the next run. When dryRun:=True, makes no network call and writes no hashes.
Private Sub SyncPlantBuckets_(ByVal url As String, ByVal secret As String, _
                              ByVal dryRun As Boolean, _
                              ByRef totalPlants As Long, ByRef totalBuckets As Long, _
                              ByRef bucketsSynced As Long, ByRef plantsSynced As Long, _
                              ByRef aborted As Boolean)
    Dim db As DAO.Database, rs As DAO.Recordset
    Dim fldTypes() As Integer
    Dim cols() As String, rawCells() As String
    Dim headerJson As String, headerKey As String
    Dim savedHashes As Collection, savedIds As Collection, seenBuckets As Collection
    Dim i As Long, n As Long, accCol As Long
    Dim buf() As Variant, hashLines() As String, rowVals() As Variant
    Dim bufCount As Long, bufCap As Long
    Dim curBucket As Long, hasBucket As Boolean, rowBucket As Long
    Dim acVal As Variant
    Dim chunk As Variant, r As Long, gotRows As Long
    Dim samplePrinted As Boolean

    totalPlants = 0
    totalBuckets = 0
    bucketsSynced = 0
    plantsSynced = 0
    aborted = False

    EnsureQueryDef_
    Set db = CurrentDb
    EnsureBucketHashTable_ db
    LoadBucketHashes_ db, savedHashes, savedIds
    Set seenBuckets = New Collection

    Set rs = db.OpenRecordset(QUERY_NAME, dbOpenSnapshot)
    n = rs.Fields.Count
    ReDim fldTypes(0 To n - 1)
    ReDim cols(0 To n - 1)
    ReDim rawCells(0 To n - 1)
    accCol = 0
    For i = 0 To n - 1
        fldTypes(i) = rs.Fields(i).Type
        cols(i) = """" & JsonEscape(rs.Fields(i).Name) & """"
        If LCase$(Trim$(rs.Fields(i).Name)) = "ac number" Then accCol = i
    Next i
    headerJson = "[" & Join(cols, ",") & "]"
    headerKey = Join(cols, Chr$(31))

    bufCap = 512
    ReDim buf(0 To bufCap - 1)
    ReDim hashLines(0 To bufCap - 1)
    bufCount = 0
    hasBucket = False

    ' Bulk-fetch 500 rows per DAO call via GetRows (2D array: col, row) to avoid ~1.3M per-cell
    ' COM property lookups when scanning the full catalogue.
    Do While Not rs.EOF
        chunk = rs.GetRows(500)
        If Not IsArray(chunk) Then Exit Do
        gotRows = UBound(chunk, 2) + 1
        For r = 0 To gotRows - 1
            acVal = chunk(accCol, r)
            If IsNumeric(acVal) Then
                rowBucket = CLng(Int(CDbl(acVal) / CDbl(PLANT_BUCKET_SIZE)))
                If hasBucket And rowBucket <> curBucket Then
                    totalBuckets = totalBuckets + 1
                    seenBuckets.Add True, CStr(curBucket)
                    If Not FlushPlantBucket_(db, url, secret, dryRun, curBucket, _
                        buf, hashLines, bufCount, n, fldTypes, headerKey, headerJson, _
                        savedHashes, bucketsSynced, plantsSynced, samplePrinted) Then
                        aborted = True
                        Exit For
                    End If
                    bufCount = 0
                End If
                curBucket = rowBucket
                hasBucket = True

                If bufCount >= bufCap Then
                    bufCap = bufCap * 2
                    ReDim Preserve buf(0 To bufCap - 1)
                    ReDim Preserve hashLines(0 To bufCap - 1)
                End If

                ReDim rowVals(0 To n - 1)
                For i = 0 To n - 1
                    rowVals(i) = chunk(i, r)
                    rawCells(i) = HashFieldValue_(rowVals(i), fldTypes(i))
                Next i
                buf(bufCount) = rowVals
                hashLines(bufCount) = Join(rawCells, Chr$(31))
                bufCount = bufCount + 1
                totalPlants = totalPlants + 1
            End If
        Next r
        If aborted Then Exit Do
    Loop

    rs.Close
    Set rs = Nothing

    If (Not aborted) And hasBucket And bufCount > 0 Then
        totalBuckets = totalBuckets + 1
        seenBuckets.Add True, CStr(curBucket)
        If Not FlushPlantBucket_(db, url, secret, dryRun, curBucket, _
            buf, hashLines, bufCount, n, fldTypes, headerKey, headerJson, _
            savedHashes, bucketsSynced, plantsSynced, samplePrinted) Then
            aborted = True
        End If
    End If

    ' Clear any previously-synced bucket that no longer has rows in Access.
    If Not aborted Then
        Dim oldId As Long, fromAc As String, toAc As String, emptyPayload As String
        For i = 1 To savedIds.Count
            oldId = savedIds.Item(i)
            If Len(LookupCollection_(seenBuckets, CStr(oldId))) = 0 Then
                If dryRun Then
                    bucketsSynced = bucketsSynced + 1
                Else
                    fromAc = Format$(CDbl(oldId) * CDbl(PLANT_BUCKET_SIZE), "0")
                    toAc = Format$(CDbl(oldId + 1) * CDbl(PLANT_BUCKET_SIZE), "0")
                    SysCmd acSysCmdSetStatus, "Updating accessions " & fromAc & "-" & _
                        Format$(CDbl(oldId + 1) * CDbl(PLANT_BUCKET_SIZE) - 1, "0") & "..."
                    DoCmd.Hourglass True
                    DoEvents
                    emptyPayload = "{""action"":""syncPlantsChunk""," & _
                                   """secret"":""" & JsonEscape(secret) & """," & _
                                   """fromAc"":" & fromAc & "," & _
                                   """toAc"":" & toAc & "," & _
                                   """header"":" & headerJson & "," & _
                                   """rows"":[]}"
                    If PostJson(url, emptyPayload) Then
                        DeleteBucketHash_ db, oldId
                        bucketsSynced = bucketsSynced + 1
                    Else
                        aborted = True
                        Exit For
                    End If
                End If
            End If
        Next i
    End If

    Set db = Nothing
End Sub

' Hash one buffered bucket; skip immediately when unchanged, otherwise build JSON for just this
' <=500-row bucket and POST syncPlantsChunk. Returns False only on a failed network POST.
Private Function FlushPlantBucket_(ByRef db As DAO.Database, ByVal url As String, ByVal secret As String, _
                                   ByVal dryRun As Boolean, ByVal bucketId As Long, _
                                   ByRef buf() As Variant, ByRef hashLines() As String, _
                                   ByVal bufCount As Long, ByVal colCount As Long, _
                                   ByRef fldTypes() As Integer, _
                                   ByVal headerKey As String, ByVal headerJson As String, _
                                   ByRef savedHashes As Collection, _
                                   ByRef bucketsSynced As Long, ByRef plantsSynced As Long, _
                                   ByRef samplePrinted As Boolean) As Boolean
    Dim hSlice() As String, bucketHash As String, savedHash As String
    Dim k As Long, i As Long

    ReDim hSlice(0 To bufCount - 1)
    For k = 0 To bufCount - 1
        hSlice(k) = hashLines(k)
    Next k
    bucketHash = HashString(headerKey & Chr$(30) & Join(hSlice, Chr$(30)))
    savedHash = LookupCollection_(savedHashes, CStr(bucketId))

    If bucketHash = savedHash Then
        FlushPlantBucket_ = True
        Exit Function
    End If

    If dryRun Then
        bucketsSynced = bucketsSynced + 1
        plantsSynced = plantsSynced + bufCount
        If Not samplePrinted Then
            Dim sampleRowsJson As String
            sampleRowsJson = BuildBucketRowsJson_(buf, bufCount, colCount, fldTypes)
            Debug.Print "sampleBucket: " & Format$(CDbl(bucketId) * CDbl(PLANT_BUCKET_SIZE), "0") & _
                        "-" & Format$(CDbl(bucketId + 1) * CDbl(PLANT_BUCKET_SIZE) - 1, "0") & _
                        " (" & bufCount & " rows, jsonLen=" & Len(sampleRowsJson) & ")"
            Debug.Print "firstRow:     " & Left$(sampleRowsJson, 400)
            samplePrinted = True
        End If
        FlushPlantBucket_ = True
        Exit Function
    End If

    Dim fromAc As String, toAc As String, endLabel As String
    Dim rowsJson As String, payload As String
    fromAc = Format$(CDbl(bucketId) * CDbl(PLANT_BUCKET_SIZE), "0")
    toAc = Format$(CDbl(bucketId + 1) * CDbl(PLANT_BUCKET_SIZE), "0")
    endLabel = Format$(CDbl(bucketId + 1) * CDbl(PLANT_BUCKET_SIZE) - 1, "0")

    SysCmd acSysCmdSetStatus, "Syncing accessions " & fromAc & "-" & endLabel & _
        " (" & bufCount & IIf(bufCount = 1, " accession", " accessions") & ")..."
    DoCmd.Hourglass True
    DoEvents

    rowsJson = BuildBucketRowsJson_(buf, bufCount, colCount, fldTypes)
    payload = "{""action"":""syncPlantsChunk""," & _
              """secret"":""" & JsonEscape(secret) & """," & _
              """fromAc"":" & fromAc & "," & _
              """toAc"":" & toAc & "," & _
              """header"":" & headerJson & "," & _
              """rows"":" & rowsJson & "}"

    If PostJson(url, payload) Then
        SaveBucketHash_ db, bucketId, bucketHash
        bucketsSynced = bucketsSynced + 1
        plantsSynced = plantsSynced + bufCount
        FlushPlantBucket_ = True
    Else
        FlushPlantBucket_ = False
    End If
End Function

' Serialize one buffered bucket (<=500 rows) into a JSON array-of-arrays.
Private Function BuildBucketRowsJson_(ByRef buf() As Variant, ByVal bufCount As Long, _
                                      ByVal colCount As Long, ByRef fldTypes() As Integer) As String
    Dim rows() As String, cells() As String, rowVals As Variant
    Dim k As Long, i As Long
    If bufCount <= 0 Then
        BuildBucketRowsJson_ = "[]"
        Exit Function
    End If
    ReDim rows(0 To bufCount - 1)
    ReDim cells(0 To colCount - 1)
    For k = 0 To bufCount - 1
        rowVals = buf(k)
        For i = 0 To colCount - 1
            cells(i) = JsonValueRaw_(rowVals(i), fldTypes(i))
        Next i
        rows(k) = "[" & Join(cells, ",") & "]"
    Next k
    BuildBucketRowsJson_ = "[" & Join(rows, ",") & "]"
End Function

' Canonical string for fast bucket hashing (no JSON escaping).
Private Function HashFieldValue_(ByVal v As Variant, ByVal fldType As Integer) As String
    If IsNull(v) Then
        HashFieldValue_ = ""
        Exit Function
    End If
    Select Case fldType
        Case dbBoolean
            HashFieldValue_ = IIf(v, "1", "0")
        Case dbByte, dbInteger, dbLong, dbSingle, dbDouble, dbCurrency, dbDecimal, dbBigInt
            HashFieldValue_ = Replace(CStr(v), ",", ".")
        Case dbDate
            HashFieldValue_ = Format$(v, "yyyy-mm-dd hh:nn:ss")
        Case Else
            HashFieldValue_ = CStr(v)
    End Select
End Function

' Format one raw DAO field value as a JSON value based on its field type.
Private Function JsonValueRaw_(ByVal v As Variant, ByVal fldType As Integer) As String
    If IsNull(v) Then
        JsonValueRaw_ = "null"
        Exit Function
    End If
    Select Case fldType
        Case dbBoolean
            JsonValueRaw_ = IIf(v, "true", "false")
        Case dbByte, dbInteger, dbLong, dbSingle, dbDouble, dbCurrency, dbDecimal, dbBigInt
            ' Force a dot decimal separator regardless of Windows regional settings.
            JsonValueRaw_ = Replace(CStr(v), ",", ".")
        Case dbDate
            JsonValueRaw_ = """" & Format$(v, "yyyy-mm-dd hh:nn:ss") & """"
        Case Else
            JsonValueRaw_ = """" & JsonEscape(CStr(v)) & """"
    End Select
End Function

' Minimal JSON string escaping. Scans via UTF-16LE byte array so the common path (no raw control
' chars < 32) returns immediately without per-character allocations.
Private Function JsonEscape(ByVal s As String) As String
    If Len(s) = 0 Then
        JsonEscape = ""
        Exit Function
    End If
    s = Replace(s, "\", "\\")
    s = Replace(s, """", "\""")
    s = Replace(s, vbCrLf, "\n")
    s = Replace(s, vbCr, "\n")
    s = Replace(s, vbLf, "\n")
    s = Replace(s, vbTab, "\t")
    ' Any OTHER control character (U+0000..U+001F: backspace, form-feed, vertical tab, NUL, ...) is
    ' illegal raw inside a JSON string -- JSON.parse on the server rejects it and the WHOLE push
    ' fails. These slip in via text pasted from Word/PDF, so escape them as \u00XX.
    Dim b() As Byte
    Dim i As Long, lastIdx As Long, hasCtrl As Boolean
    b = s
    lastIdx = UBound(b)
    For i = 0 To lastIdx Step 2
        If b(i + 1) = 0 And b(i) < 32 Then
            hasCtrl = True
            Exit For
        End If
    Next i
    If Not hasCtrl Then
        JsonEscape = s
        Exit Function
    End If
    Dim parts() As String, k As Long, code As Long
    ReDim parts(0 To Len(s) - 1)
    k = 0
    For i = 0 To lastIdx Step 2
        If b(i + 1) = 0 And b(i) < 32 Then
            code = b(i)
            parts(k) = "\u" & Right$("000" & Hex$(code), 4)
        Else
            parts(k) = Mid$(s, k + 1, 1)
        End If
        k = k + 1
    Next i
    JsonEscape = Join(parts, "")
End Function

' POST the payload. Returns True only on HTTP 200 with an {"ok":true} body. Thin wrapper around
' PostJsonResponse for callers (the plant push, markSalesSynced) that only need success/failure.
Private Function PostJson(ByVal url As String, ByVal payload As String) As Boolean
    Dim body As String
    PostJson = PostJsonResponse(url, payload, body)
End Function

' POST the payload, returning the response body byref (so sales-in can parse the pendingSales JSON).
' Returns True only on HTTP 200 with an {"ok":true} body. Apps Script 302-redirects /exec to
' googleusercontent.com; ServerXMLHTTP 6.0 follows that automatically and returns the final JSON.
Private Function PostJsonResponse(ByVal url As String, ByVal payload As String, _
                                  ByRef respBody As String) As Boolean
    Dim http As Object
    respBody = ""
    On Error GoTo Fail
    Set http = CreateObject("MSXML2.ServerXMLHTTP.6.0")
    http.setTimeouts T_RESOLVE, T_CONNECT, T_SEND, T_RECEIVE
    http.Open "POST", url, False
    http.setRequestHeader "Content-Type", "application/json;charset=UTF-8"
    http.send payload
    If http.Status = 200 Then
        ' Success only when the body explicitly says ok:true AND does not say ok:false, so an error
        ' body that merely echoes the substring "ok":true (e.g. in a message) can't read as success.
        respBody = http.responseText
        PostJsonResponse = (InStr(1, respBody, """ok"":true", vbTextCompare) > 0) And _
                           (InStr(1, respBody, """ok"":false", vbTextCompare) = 0)
    End If
    Exit Function
Fail:
    PostJsonResponse = False
End Function

' Deterministic 31-bit polynomial hash over UTF-16LE code units, returned as hex.
' Converts the string to a Byte() array once (zero Mid$ allocations) and uses Double for exact
' integer math < 2^53. Collision risk is negligible for bucket change detection.
Private Function HashString(ByVal s As String) As String
    Const P As Double = 2147483647#    ' 2^31 - 1 (Mersenne prime)
    Const M As Double = 131#
    Dim b() As Byte
    Dim h As Double, t As Double, code As Double
    Dim i As Long, lastIdx As Long
    If Len(s) = 0 Then
        HashString = "0"
        Exit Function
    End If
    b = s
    lastIdx = UBound(b)
    For i = 0 To lastIdx Step 2
        code = CDbl(b(i)) + CDbl(b(i + 1)) * 256#
        t = h * M + code
        h = t - Int(t / P) * P         ' h = t mod P, stays < 2^31, exact in Double
    Next i
    HashString = Hex$(CLng(h))
End Function
