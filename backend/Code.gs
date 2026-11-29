/**
 * Google Apps Script Web App for the Nursery app. POST actions, authorised by a shared secret
 * stored in Script Properties (key SHARED_SECRET). Device-bound actions (getPlants, append*,
 * plantListSync) also claim/verify against the "Users" tab (device_prefix, name, secret) — see
 * ADR-0017 / ADR-0018.
 *
 *   - plantListSync   -> one round trip: optional queue appends then plant-list import (new app)
 *   - getPlants       -> reads the "Plants" sheet, returns in-stock plant objects (compat for old apps)
 *   - replacePlants   -> full-mirror rewrite of the "Plants" sheet from Access (compat)
 *   - syncPlantsChunk -> range-scoped [fromAc, toAc) replace of "AllPlants" (all stock) and
 *                        in-stock-only sync of "Plants" (for reports and device sync)
 *   - appendSales     -> appends sales rows to "Sales" (deduped by receipt #), stamping each newly
 *                        appended row's sync_status "Pending" for the Access reverse sync (auto-export/push),
 *                        and predicts Plants-tab stock deductions (#80)
 *   - appendCulls     -> appends cull rows to "Culls" (deduped by cull_id), stamping sync_status,
 *                        and predicts Plants-tab stock deductions (#80)
 *   - appendPrintLabels -> appends label print rows to "PrintQueue" (deduped by queue_id), stamping sync_status
 *   - appendRepots    -> appends repot rows to "Repots" (deduped by repot_id), stamping sync_status,
 *                        and predicts Plants-tab absolute stock + ForSale (#80 for repots)
 *   - pendingSales    -> returns every "Sales" row whose sync_status is "Pending" (Access reverse sync)
 *   - markSalesSynced -> sets sync_status by (receipt,item_seq) key (Access reverse sync, status-agnostic)
 *   - pendingCulls    -> returns every "Culls" row whose sync_status is "Pending" (Access reverse sync)
 *   - markCullsSynced -> sets sync_status by cull_id key (Access reverse sync, status-agnostic)
 *   - pendingPrintLabels -> returns every "PrintQueue" row whose sync_status is "Pending" (Access reverse sync)
 *   - markPrintLabelsSynced -> sets sync_status by queue_id key (Access reverse sync, status-agnostic)
 *   - pendingRepots   -> returns every "Repots" row whose sync_status is "Pending" (Access reverse sync)
 *   - markRepotsSynced -> sets sync_status by repot_id key (Access reverse sync, status-agnostic)
 *
 * Every action also stamps a "SyncStatus" sheet (rolling log of the last 500 sync events, newest
 * first; columns Event, Direction, Last Sync, Detail, Device Prefix) so the Sheet shows recent
 * plant pushes from Access and pulls / pushes with the device. Device Prefix is filled when a
 * device is a party; blank for Access↔Sheet-only events.
 *
 * Plant-list fingerprints for conditional getPlants / plantListSync are cached in Script Properties
 * (key PLANT_LIST_FINGERPRINT) — see ADR-0016 / ADR-0018.
 *
 * Requires a second script file `shared.gs` containing the contents of shared.js.
 */

function doPost(e) {
  try {
    var body = JSON.parse(e.postData.contents);
    var secret = getSecret_();
    if (!isAuthorized(body, secret)) {
      return json_({ ok: false, error: 'Unauthorized' });
    }
    // Device-bound actions claim/verify inside their handler's document lock so
    // getPlants/append*/plantListSync take one waitLock, not two.
    switch (body.action) {
      case 'plantListSync': return handlePlantListSync_(body);
      case 'getPlants': return handleGetPlants_(body);
      case 'replacePlants': return handleReplacePlants_(body);
      case 'syncPlantsChunk': return handleSyncPlantsChunk_(body);
      case 'appendSales': return handleAppendSales_(body);
      case 'appendCulls': return handleAppendCulls_(body);
      case 'appendPrintLabels': return handleAppendPrintLabels_(body);
      case 'appendRepots': return handleAppendRepots_(body);
      case 'pendingSales': return handlePendingSales_();
      case 'markSalesSynced': return handleMarkSalesSynced_(body);
      case 'pendingCulls': return handlePendingCulls_();
      case 'markCullsSynced': return handleMarkCullsSynced_(body);
      case 'pendingPrintLabels': return handlePendingPrintLabels_();
      case 'markPrintLabelsSynced': return handleMarkPrintLabelsSynced_(body);
      case 'pendingRepots': return handlePendingRepots_();
      case 'markRepotsSynced': return handleMarkRepotsSynced_(body);
      default: return json_({ ok: false, error: 'Unknown action: ' + body.action });
    }
  } catch (err) {
    // Don't echo internal error text (sheet names, runtime messages) to the caller — this runs
    // around JSON.parse and the auth check, so it's reachable before a request is even authorised.
    console.error(err);
    return json_({ ok: false, error: 'Bad request' });
  }
}

/**
 * Claim or verify the device against the Users tab (device_prefix / name / secret).
 * First successful call for a prefix writes the device secret; later calls must match.
 * Caller MUST hold the document lock so two phones cannot race-claim the same prefix
 * and so getPlants/append* do not pay a second waitLock (hot path for the sync ticker).
 * Returns a plain { ok, error? } object (not a ContentService response).
 */
function authorizeDeviceRequest_(body) {
  var ss = SpreadsheetApp.getActive();
  var sheet = ss.getSheetByName('Users');
  var values = [];
  if (sheet && sheet.getLastRow() > 0) {
    values = sheet.getDataRange().getValues();
  }
  var plan = planDeviceAuthorization(values, body.devicePrefix, body.deviceSecret);
  if (!plan.ok) return { ok: false, error: plan.error };

  if (plan.mutated) {
    if (!sheet) {
      sheet = ss.insertSheet('Users');
    }
    var out = plan.values;
    sheet.clearContents();
    sheet.getRange(1, 1, out.length, out[0].length).setValues(out);
    // Keep device_prefix + secret as plain text (leading zeros / long tokens).
    var header = out[0];
    forceTextColumn_(sheet, 1, out.length, headerColIndex(header, 'device_prefix'));
    forceTextColumn_(sheet, 1, out.length, headerColIndex(header, 'secret'));
  }
  return { ok: true };
}

/**
 * Run device claim/verify; on failure return a JSON error response for the HTTP handler.
 * Caller holds the document lock.
 */
function requireDeviceAuthorization_(body) {
  var deviceAuth = authorizeDeviceRequest_(body);
  if (!deviceAuth.ok) {
    return json_({ ok: false, error: deviceAuth.error || 'Unauthorized' });
  }
  return null;
}

function doGet() {
  return json_({ ok: true, message: 'Nursery backend is running. Use POST.' });
}

function getSecret_() {
  return PropertiesService.getScriptProperties().getProperty('SHARED_SECRET');
}

var PLANT_LIST_FINGERPRINT_KEY_ = 'PLANT_LIST_FINGERPRINT';
var DEVICE_PLANTS_CACHE_PREFIX_ = 'PLANTS_V1:';
var DEVICE_PLANTS_CACHE_TTL_SEC_ = 21600; // 6 hours (Apps Script max)
var DEVICE_PLANTS_CACHE_MAX_CHUNKS_ = 50;

function getCachedPlantListFingerprint_() {
  return PropertiesService.getScriptProperties().getProperty(PLANT_LIST_FINGERPRINT_KEY_);
}

function setCachedPlantListFingerprint_(fingerprint) {
  PropertiesService.getScriptProperties().setProperty(PLANT_LIST_FINGERPRINT_KEY_, String(fingerprint || ''));
}

/**
 * Fetch the parsed in-stock device plant list from DocumentCache keyed by `fingerprint`.
 * Returns null on cache miss, partial eviction, or any error (caller falls back to reading Plants).
 */
function getCachedDevicePlants_(fingerprint) {
  var fp = String(fingerprint || '').trim();
  if (!fp) return null;
  try {
    var cache = CacheService.getDocumentCache();
    if (!cache) return null;
    var prefix = DEVICE_PLANTS_CACHE_PREFIX_ + fp + ':';
    var meta = cache.get(prefix + 'meta');
    if (meta === null || meta === undefined) return null;
    var count = Number(meta);
    if (!isFinite(count) || Math.floor(count) !== count || count < 0 || count > DEVICE_PLANTS_CACHE_MAX_CHUNKS_) {
      return null;
    }
    if (count === 0) return [];
    var keys = new Array(count);
    for (var i = 0; i < count; i++) keys[i] = prefix + i;
    var raw = joinCacheChunks(cache.getAll(keys), prefix, count);
    if (raw === null) return null;
    var parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : null;
  } catch (e) {
    return null;
  }
}

/** Best-effort write of the parsed in-stock device plant list into DocumentCache keyed by `fingerprint`. */
function putCachedDevicePlants_(fingerprint, plants) {
  var fp = String(fingerprint || '').trim();
  if (!fp || !Array.isArray(plants)) return;
  try {
    var cache = CacheService.getDocumentCache();
    if (!cache) return;
    var chunks = splitCacheChunks(JSON.stringify(plants), DEVICE_PLANTS_CACHE_CHUNK_LEN);
    if (chunks.length > DEVICE_PLANTS_CACHE_MAX_CHUNKS_) return;
    var prefix = DEVICE_PLANTS_CACHE_PREFIX_ + fp + ':';
    var map = {};
    map[prefix + 'meta'] = String(chunks.length);
    for (var i = 0; i < chunks.length; i++) map[prefix + i] = chunks[i];
    cache.putAll(map, DEVICE_PLANTS_CACHE_TTL_SEC_);
  } catch (e) {
    // Best-effort only: cache errors must never fail sync.
  }
}

/**
 * Read only the wanted columns of `sheet` across `[startRow .. startRow+numRows-1]`, coalesced
 * into contiguous column spans so device syncs skip heavy Access-only columns (Description,
 * Cultivation Notes, etc.). Optional `maxGap` bridges tiny gaps to cut Sheets RPCs.
 * Row alignment matches the sheet 1-to-1.
 */
function readSheetColumns_(sheet, startRow, numRows, fullHeader, wantedLowerNames, maxGap) {
  if (!sheet || numRows < 1 || !fullHeader || !fullHeader.length) return [];
  var spans = selectColumnSpans(fullHeader, wantedLowerNames, maxGap);
  if (!spans.length) return [];
  var selectedCols = 0;
  for (var s = 0; s < spans.length; s++) selectedCols += spans[s].width;
  if (spans.length === 1 && spans[0].startCol === 0 && selectedCols === fullHeader.length) {
    return sheet.getRange(startRow, 1, numRows, fullHeader.length).getValues();
  }
  var blocks = spans.map(function (sp) {
    return sheet.getRange(startRow, sp.startCol + 1, numRows, sp.width).getValues();
  });
  var out = new Array(numRows);
  for (var r = 0; r < numRows; r++) {
    var row = [];
    for (var b = 0; b < blocks.length; b++) {
      var slice = blocks[b][r];
      for (var c = 0; c < slice.length; c++) row.push(slice[c]);
    }
    out[r] = row;
  }
  return out;
}

/**
 * Read the Plants sheet (header + all rows) projected to `DEVICE_PLANT_COLUMNS` only
 * (bridging 1-column gaps like Family to cut Sheets RPCs while skipping Description/Cultivation Notes).
 * Preserves 0-based `rowIndex` alignment with the live sheet for `predictStockUpdates`.
 */
function readDevicePlantValues_(sheet) {
  if (!sheet || sheet.getLastRow() < 1) return [];
  var lastRow = sheet.getLastRow();
  var lastCol = sheet.getLastColumn();
  if (lastCol < 1) return [];
  var header = sheet.getRange(1, 1, 1, lastCol).getValues()[0];
  var projected = readSheetColumns_(sheet, 1, lastRow, header, DEVICE_PLANT_COLUMNS, 1);
  return projected.length ? projected : [header];
}

/** Recompute and store the plant-list fingerprint + cache from the current Plants sheet (in-stock only). */
function refreshPlantListFingerprint_() {
  var sheet = SpreadsheetApp.getActive().getSheetByName('Plants');
  if (!sheet) {
    setCachedPlantListFingerprint_('');
    return '';
  }
  var plants = parseDevicePlants(readDevicePlantValues_(sheet));
  var fp = computePlantListFingerprint(plants);
  setCachedPlantListFingerprint_(fp);
  putCachedDevicePlants_(fp, plants);
  return fp;
}

function withDocumentLock_(fn) {
  var lock = LockService.getDocumentLock();
  try {
    lock.waitLock(30000);
  } catch (e) {
    return json_({ ok: false, error: 'Sheet busy, please retry' });
  }
  try {
    return fn();
  } finally {
    lock.releaseLock();
  }
}

function handlePlantListSync_(body) {
  return withDocumentLock_(function () {
    var denied = requireDeviceAuthorization_(body);
    if (denied) return denied;

    var hasSales = !!(body && body.sales);
    var hasCulls = !!(body && body.culls);
    var hasLabels = !!(body && body.printLabels);
    var hasRepots = !!(body && body.repots);
    var hasStockQueue = hasSales || hasCulls || hasRepots;
    var hasAnyQueue = hasStockQueue || hasLabels;
    var reqFp = String((body && body.plantListFingerprint) || '').trim();
    var hasReqFp = reqFp !== '';
    var cached = getCachedPlantListFingerprint_();
    var fpMatches = plantListFingerprintMatches(reqFp, cached);

    if (!hasAnyQueue && fpMatches) {
      return json_({
        ok: true,
        unchanged: true,
        plantListFingerprint: String(cached).trim(),
      });
    }

    var state = { cachedFingerprint: cached };
    if (hasStockQueue) {
      state.plantsValues = readDevicePlantValues_(SpreadsheetApp.getActive().getSheetByName('Plants'));
    } else if (!fpMatches) {
      // Only serve DocumentCache when the caller sent a non-blank (stale) fingerprint.
      // Omitted/blank fingerprint (manual ↻ force-refresh, ADR-0016) reads Plants fresh and
      // self-heals both the cached fingerprint and DocumentCache.
      var cachedPlants = hasReqFp ? getCachedDevicePlants_(cached) : null;
      if (cachedPlants !== null) {
        state.cachedPlants = cachedPlants;
      } else {
        state.plantsValues = readDevicePlantValues_(SpreadsheetApp.getActive().getSheetByName('Plants'));
      }
    }
    // Else: printLabels-only with matching fingerprint — skip reading Plants completely.
    if (hasSales) state.salesValues = sheetValues_('Sales');
    if (hasCulls) state.cullsValues = sheetValues_('Culls');
    if (hasLabels) state.printLabelsValues = sheetValues_('PrintQueue');
    if (hasRepots) state.repotsValues = sheetValues_('Repots');

    var plan = planPlantListSync(body, state);
    applyPlantListSyncWrites_(plan.writes);
    applyPlantListSyncStock_(plan.stockUpdates);
    if (plan.cacheFingerprint) {
      setCachedPlantListFingerprint_(plan.cacheFingerprint);
      if (plan.cachePlants) {
        putCachedDevicePlants_(plan.cacheFingerprint, plan.cachePlants);
      }
    }

    var prefix = body.devicePrefix;
    stampPlantListSyncQueues_(plan.response, prefix);
    if (plan.stampPlantList) {
      var n = plan.response.count || 0;
      recordSync_('Plant list to device', 'Sheet → device', n + ' plants', prefix);
    }
    return json_(plan.response);
  });
}

function sheetValues_(name) {
  var sheet = SpreadsheetApp.getActive().getSheetByName(name);
  if (!sheet || sheet.getLastRow() < 1) return [];
  return sheet.getDataRange().getValues();
}

function applyPlantListSyncWrites_(writes) {
  var specs = [
    { key: 'sales', sheetName: 'Sales', keyColumn: 'receipt' },
    { key: 'culls', sheetName: 'Culls', keyColumn: 'cull_id' },
    { key: 'printLabels', sheetName: 'PrintQueue', keyColumn: 'queue_id' },
    { key: 'repots', sheetName: 'Repots', keyColumn: 'repot_id' },
  ];
  for (var i = 0; i < specs.length; i++) {
    var spec = specs[i];
    var w = writes && writes[spec.key];
    if (!w || !w.rowsToAppend || !w.rowsToAppend.length) continue;
    var sheet = getOrCreateExportSheet_(spec.sheetName, w.header);
    var keyCol = salesColIndex(w.header, spec.keyColumn);
    if (keyCol < 0) keyCol = 0;
    var accCol = salesColIndex(w.header, 'accession');
    var lastRow = sheet.getLastRow();
    var startRow = lastRow + 1;
    forceTextColumn_(sheet, startRow, w.rowsToAppend.length, keyCol);
    forceTextColumn_(sheet, startRow, w.rowsToAppend.length, accCol);
    sheet.getRange(startRow, 1, w.rowsToAppend.length, w.header.length).setValues(w.rowsToAppend);
    var statusCol = salesColIndex(sheetHeaderRow_(sheet), 'sync_status');
    stampPending_(sheet, startRow, w.rowsToAppend.length, statusCol);
  }
}

function applyPlantListSyncStock_(stockUpdates) {
  if (!stockUpdates || !stockUpdates.length) return;
  var plantsSheet = SpreadsheetApp.getActive().getSheetByName('Plants');
  if (!plantsSheet || plantsSheet.getLastRow() < 2) return;
  var header = plantsSheet.getRange(1, 1, 1, plantsSheet.getLastColumn()).getValues()[0];
  var iPots = headerColIndex(header, 'potsinnursery');
  var iTubes = headerColIndex(header, 'tubesinnursery');
  var iMisc = headerColIndex(header, 'miscinnursery');
  if (iPots < 0 || iTubes < 0 || iMisc < 0) return;

  try {
    for (var s = 0; s < stockUpdates.length; s++) {
      var item = stockUpdates[s];
      var updates = item.updates || [];
      if (!updates.length) continue;
      writePredictedStockColumn_(plantsSheet, updates, iPots, 'pots');
      writePredictedStockColumn_(plantsSheet, updates, iTubes, 'tubes');
      writePredictedStockColumn_(plantsSheet, updates, iMisc, 'misc');
      if (item.kind === 'repots') {
        var iStock = headerColIndex(header, 'stockinnursery');
        var iPotsFs = headerColIndex(header, 'potsforsale');
        var iTubesFs = headerColIndex(header, 'tubesforsale');
        var iMiscFs = headerColIndex(header, 'miscforsale');
        if (iStock >= 0) writePredictedStockColumn_(plantsSheet, updates, iStock, 'stock');
        if (iPotsFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iPotsFs, 'potsForSale');
        if (iTubesFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iTubesFs, 'tubesForSale');
        if (iMiscFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iMiscFs, 'miscForSale');
      }
    }
  } catch (e) {
    console.error('applyPlantListSyncStock_ failed:', e);
  }
}

function stampPlantListSyncQueues_(response, devicePrefix) {
  var specs = [
    { key: 'sales', event: 'Sales from device' },
    { key: 'culls', event: 'Culls from device' },
    { key: 'printLabels', event: 'Print labels from device' },
    { key: 'repots', event: 'Repots from device' },
  ];
  for (var i = 0; i < specs.length; i++) {
    var result = response && response[specs[i].key];
    if (!result || result.error) continue;
    recordSync_(
      specs[i].event,
      'device → Sheet',
      'appended ' + result.appended + ', skipped ' + result.skipped,
      devicePrefix,
    );
  }
}

function handleGetPlants_(body) {
  return withDocumentLock_(function () {
    var denied = requireDeviceAuthorization_(body);
    if (denied) return denied;

    var reqFp = String((body && body.plantListFingerprint) || '').trim();
    var cached = getCachedPlantListFingerprint_();
    if (plantListFingerprintMatches(reqFp, cached)) {
      return json_({
        ok: true,
        unchanged: true,
        plantListFingerprint: String(cached).trim(),
      });
    }

    // Only serve DocumentCache when caller sent a stale fingerprint; omitted fingerprint
    // (manual ↻ force-refresh, ADR-0016) reads Plants fresh to self-heal caches.
    var cachedPlants = reqFp ? getCachedDevicePlants_(cached) : null;
    if (cachedPlants !== null && cached) {
      recordSync_('Plant list to device', 'Sheet → device', cachedPlants.length + ' plants', body.devicePrefix);
      return json_({
        ok: true,
        plants: cachedPlants,
        count: cachedPlants.length,
        plantListFingerprint: String(cached).trim(),
        updatedAt: new Date().toISOString(),
      });
    }

    var sheet = SpreadsheetApp.getActive().getSheetByName('Plants');
    if (!sheet) return json_({ ok: false, error: 'No "Plants" sheet found' });
    var values = readDevicePlantValues_(sheet);
    var plants = parseDevicePlants(values);
    var fingerprint = computePlantListFingerprint(plants);
    setCachedPlantListFingerprint_(fingerprint);
    putCachedDevicePlants_(fingerprint, plants);
    recordSync_('Plant list to device', 'Sheet → device', plants.length + ' plants', body.devicePrefix);
    return json_({
      ok: true,
      plants: plants,
      count: plants.length,
      plantListFingerprint: fingerprint,
      updatedAt: new Date().toISOString(),
    });
  });
}

function handleReplacePlants_(body) {
  if (!body.header || !body.rows) return json_({ ok: false, error: 'Missing header/rows' });

  return withDocumentLock_(function () {
    var ss = SpreadsheetApp.getActive();
    var sheet = ss.getSheetByName('Plants');
    if (!sheet) sheet = ss.insertSheet('Plants');

    var plan = planPlantReplace(body.header, body.rows);
    if (plan.header.length === 0) return json_({ ok: false, error: 'Empty header' });
    var accCol = accessionColIndex(plan.header);
    if (accCol < 0) accCol = 0;

    var out = [plan.header].concat(plan.rows);

    sheet.clearContents();
    if (plan.rows.length > 0) forceTextColumn_(sheet, 2, plan.rows.length, accCol);
    sheet.getRange(1, 1, out.length, plan.header.length).setValues(out);

    var devicePlants = parseDevicePlants(out);
    var fingerprint = computePlantListFingerprint(devicePlants);
    setCachedPlantListFingerprint_(fingerprint);
    putCachedDevicePlants_(fingerprint, devicePlants);

    recordSync_('Plants from Access', 'Access → Sheet', plan.rows.length + ' plants', '');
    return json_({ ok: true, written: plan.rows.length });
  });
}

function formatChunkLabel_(fromAc, toAc) {
  if (fromAc !== null && toAc !== null) return 'accessions ' + fromAc + '–' + (toAc - 1);
  if (fromAc !== null) return 'accessions ' + fromAc + '+';
  if (toAc !== null) return 'accessions <' + toAc;
  return 'all accessions';
}

function applyPlantChunkToSheet_(sheet, incomingHeader, incomingRows, fromAc, toAc, opts) {
  var inStockOnly = !!(opts && opts.inStockOnly);
  var lastRow = sheet.getLastRow();
  var lastCol = sheet.getLastColumn();
  var existingHeader = lastRow >= 1 && lastCol >= 1
    ? sheet.getRange(1, 1, 1, lastCol).getValues()[0]
    : [];
  var existingAccCol = accessionColIndex(existingHeader);
  if (existingAccCol < 0) existingAccCol = 0;
  var existingAccessions = [];
  if (lastRow >= 2 && lastCol >= 1) {
    var accRange = sheet.getRange(2, existingAccCol + 1, lastRow - 1, 1).getValues();
    for (var i = 0; i < accRange.length; i++) existingAccessions.push(accRange[i][0]);
  }

  var plan = planPlantChunkSync(
    existingHeader, existingAccessions, incomingHeader, incomingRows, fromAc, toAc,
  );
  if (plan.error) return { error: plan.error };

  var accCol = accessionColIndex(plan.header);
  if (accCol < 0) accCol = 0;
  var numCols = plan.header.length;

  if (plan.mode === 'rebuild') {
    var fullExisting = lastRow >= 1 && lastCol >= 1 ? sheet.getDataRange().getValues() : [];
    var merged = mergePlantChunkFull(fullExisting, plan.header, plan.rows, plan.fromAc, plan.toAc);
    var mergedRows = inStockOnly ? filterInStockRows(merged.header, merged.rows) : merged.rows;
    var out = [merged.header].concat(mergedRows);
    sheet.clearContents();
    if (mergedRows.length > 0) forceTextColumn_(sheet, 2, mergedRows.length, accCol);
    sheet.getRange(1, 1, out.length, merged.header.length).setValues(out);
    return {
      ok: true,
      mode: 'rebuild',
      mutated: true,
      written: plan.rows.length,
      header: merged.header,
      rows: plan.rows,
      fromAc: plan.fromAc,
      toAc: plan.toAc,
      rebuiltValues: out,
    };
  }

  var newCount = plan.rows.length;
  var mutated = plan.headerChanged || plan.deleteCount > 0 || newCount > 0;
  if (!mutated) {
    return {
      ok: true,
      mode: 'slice',
      mutated: false,
      written: 0,
      header: plan.header,
      rows: plan.rows,
      fromAc: plan.fromAc,
      toAc: plan.toAc,
    };
  }

  var startRow = plan.startIndex + 2;
  if (plan.headerChanged) {
    sheet.getRange(1, 1, 1, numCols).setValues([plan.header]);
  }

  if (newCount > plan.deleteCount) {
    if (!plan.isTail) {
      sheet.insertRowsBefore(startRow + plan.deleteCount, newCount - plan.deleteCount);
    }
    forceTextColumn_(sheet, startRow, newCount, accCol);
    sheet.getRange(startRow, 1, newCount, numCols).setValues(plan.rows);
  } else if (newCount === plan.deleteCount) {
    if (newCount > 0) {
      forceTextColumn_(sheet, startRow, newCount, accCol);
      sheet.getRange(startRow, 1, newCount, numCols).setValues(plan.rows);
    }
  } else {
    if (newCount > 0) {
      forceTextColumn_(sheet, startRow, newCount, accCol);
      sheet.getRange(startRow, 1, newCount, numCols).setValues(plan.rows);
    }
    var excess = plan.deleteCount - newCount;
    if (plan.isTail) {
      sheet.getRange(startRow + newCount, 1, excess, Math.max(numCols, lastCol)).clearContent();
    } else {
      sheet.deleteRows(startRow + newCount, excess);
    }
  }

  return {
    ok: true,
    mode: 'slice',
    mutated: true,
    written: newCount,
    header: plan.header,
    rows: plan.rows,
    fromAc: plan.fromAc,
    toAc: plan.toAc,
  };
}

function handleSyncPlantsChunk_(body) {
  if (!body.header || !body.rows) return json_({ ok: false, error: 'Missing header/rows' });

  return withDocumentLock_(function () {
    var ss = SpreadsheetApp.getActive();
    var allPlantsSheet = ss.getSheetByName('AllPlants');
    if (!allPlantsSheet) allPlantsSheet = ss.insertSheet('AllPlants');

    var allResult = applyPlantChunkToSheet_(
      allPlantsSheet, body.header, body.rows, body.fromAc, body.toAc, { inStockOnly: false },
    );
    if (allResult.error) return json_({ ok: false, error: allResult.error });

    // Keep the in-stock "Plants" sheet (reports + device sync) in lockstep with AllPlants.
    var plantsSheet = ss.getSheetByName('Plants');
    var plantsWasEmpty = !plantsSheet || plantsSheet.getLastRow() === 0;
    if (!plantsSheet) plantsSheet = ss.insertSheet('Plants');

    var inStockRows = filterInStockRows(allResult.header, allResult.rows);
    var plantsResult;
    if (plantsWasEmpty && allPlantsSheet.getLastRow() > 1 + allResult.written) {
      var allValues = allResult.rebuiltValues || allPlantsSheet.getDataRange().getValues();
      var allHeader = allValues.length ? allValues[0] : allResult.header;
      var allInStock = filterInStockRows(allHeader, allValues.slice(1));
      var rebuiltOut = [allHeader].concat(allInStock);
      var accCol = accessionColIndex(allHeader);
      if (accCol < 0) accCol = 0;
      plantsSheet.clearContents();
      if (allInStock.length > 0) forceTextColumn_(plantsSheet, 2, allInStock.length, accCol);
      plantsSheet.getRange(1, 1, rebuiltOut.length, allHeader.length).setValues(rebuiltOut);
      plantsResult = { ok: true, mode: 'rebuild', mutated: true, rebuiltValues: rebuiltOut };
    } else {
      plantsResult = applyPlantChunkToSheet_(
        plantsSheet, allResult.header, inStockRows, allResult.fromAc, allResult.toAc, { inStockOnly: true },
      );
      if (plantsResult.error) return json_({ ok: false, error: plantsResult.error });
    }

    if (plantsResult.rebuiltValues) {
      var rebuiltPlants = parseDevicePlants(plantsResult.rebuiltValues);
      var rebuiltFp = computePlantListFingerprint(rebuiltPlants);
      setCachedPlantListFingerprint_(rebuiltFp);
      putCachedDevicePlants_(rebuiltFp, rebuiltPlants);
    } else if (plantsResult.mutated || !getCachedPlantListFingerprint_()) {
      refreshPlantListFingerprint_();
    }

    recordSync_(
      'Plants from Access',
      'Access → Sheet',
      formatChunkLabel_(allResult.fromAc, allResult.toAc) + ': ' + allResult.written +
        (allResult.written === 1 ? ' accession' : ' accessions'),
      '',
    );
    return json_({
      ok: true,
      written: allResult.written,
      inStockWritten: inStockRows.length,
      mode: allResult.mode,
    });
  });
}

function handleAppendCulls_(body) {
  return handleAppendExport_(body, {
    sheetName: 'Culls',
    keyColumn: 'cull_id',
    syncEvent: 'Culls from device',
    validate: validateAppendCullsNotes,
    predictKind: 'culls',
  });
}

function handleAppendPrintLabels_(body) {
  return handleAppendExport_(body, {
    sheetName: 'PrintQueue',
    keyColumn: 'queue_id',
    syncEvent: 'Print labels from device',
    validate: validateAppendPrintLabelCopies,
  });
}

function handleAppendRepots_(body) {
  return handleAppendExport_(body, {
    sheetName: 'Repots',
    keyColumn: 'repot_id',
    syncEvent: 'Repots from device',
    validate: validateAppendRepotCounts,
    predictKind: 'repots',
  });
}

function handleAppendSales_(body) {
  return handleAppendExport_(body, {
    sheetName: 'Sales',
    keyColumn: 'receipt',
    syncEvent: 'Sales from device',
    predictKind: 'sales',
  });
}

function handleAppendExport_(body, opts) {
  if (!body.header || !body.rows) return json_({ ok: false, error: 'Missing header/rows' });
  if (opts.validate) {
    var notesError = opts.validate(body.header, body.rows);
    if (notesError) return json_({ ok: false, error: notesError });
  }

  return withDocumentLock_(function () {
    var denied = requireDeviceAuthorization_(body);
    if (denied) return denied;

    var sheet = getOrCreateExportSheet_(opts.sheetName, body.header);
    var keyCol = salesColIndex(body.header, opts.keyColumn);
    if (keyCol < 0) keyCol = 0;
    var accCol = salesColIndex(body.header, 'accession');
    var lastRow = sheet.getLastRow();
    var existing = [];
    if (lastRow > 1) {
      existing = sheet.getRange(2, keyCol + 1, lastRow - 1, 1)
        .getValues().map(function (r) { return String(r[0]); });
    }
    var result = filterNewRows(body.rows, existing, keyCol);
    if (result.rows.length > 0) {
      var startRow = lastRow + 1;
      forceTextColumn_(sheet, startRow, result.rows.length, keyCol);
      forceTextColumn_(sheet, startRow, result.rows.length, accCol);
      sheet.getRange(startRow, 1, result.rows.length, body.header.length).setValues(result.rows);
      var statusCol = salesColIndex(sheetHeaderRow_(sheet), 'sync_status');
      stampPending_(sheet, startRow, result.rows.length, statusCol);
      if (opts.predictKind) {
        // Best-effort (#80): prediction failure must not fail or roll back the append.
        try {
          predictPlantsStock_(body.header, result.rows, opts.predictKind);
        } catch (e) {
          // Access replacePlants will self-correct on the next reverse sync.
          console.error('predictPlantsStock_ failed after append:', e);
        }
      }
    }
    recordSync_(opts.syncEvent, 'device → Sheet',
      'appended ' + result.rows.length + ', skipped ' + result.skipped, body.devicePrefix);
    return json_({ ok: true, appended: result.rows.length, skipped: result.skipped });
  });
}

/**
 * Apply predicted stock to the Plants tab for newly appended sales/cull/repot rows.
 * Sales/culls: deduct Pots/Tubes/Misc only. Repots: SET T/P/M/Stock + three *ForSale flags.
 * Caller holds the document lock. Swallows nothing — callers wrap in try/catch.
 * Columns are not always contiguous on the Access mirror, so each stock column is batch-written
 * separately (same contiguous-run pattern as applyExportMarks_).
 */
function predictPlantsStock_(exportHeader, appendedRows, kind) {
  var plantsSheet = SpreadsheetApp.getActive().getSheetByName('Plants');
  if (!plantsSheet || plantsSheet.getLastRow() < 2) return;
  var values = readDevicePlantValues_(plantsSheet);
  var updates = predictStockUpdates(values, exportHeader, appendedRows, kind);
  if (!updates.length) return;

  var header = sheetHeaderRow_(plantsSheet);
  var iPots = headerColIndex(header, 'potsinnursery');
  var iTubes = headerColIndex(header, 'tubesinnursery');
  var iMisc = headerColIndex(header, 'miscinnursery');
  if (iPots < 0 || iTubes < 0 || iMisc < 0) return;

  // Refresh even if a later column write throws: otherwise Script Properties can
  // stay on the pre-mutation fingerprint and getPlants may answer unchanged
  // while Plants already reflects a partial prediction (ADR-0016).
  try {
    writePredictedStockColumn_(plantsSheet, updates, iPots, 'pots');
    writePredictedStockColumn_(plantsSheet, updates, iTubes, 'tubes');
    writePredictedStockColumn_(plantsSheet, updates, iMisc, 'misc');
    if (kind === 'repots') {
      var iStock = headerColIndex(header, 'stockinnursery');
      var iPotsFs = headerColIndex(header, 'potsforsale');
      var iTubesFs = headerColIndex(header, 'tubesforsale');
      var iMiscFs = headerColIndex(header, 'miscforsale');
      if (iStock >= 0) writePredictedStockColumn_(plantsSheet, updates, iStock, 'stock');
      if (iPotsFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iPotsFs, 'potsForSale');
      if (iTubesFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iTubesFs, 'tubesForSale');
      if (iMiscFs >= 0) writePredictedStockColumn_(plantsSheet, updates, iMiscFs, 'miscForSale');
    }
  } finally {
    refreshPlantListFingerprint_();
  }
}

/** Batch-write one stock column for sorted updates, coalescing contiguous plant rows. */
function writePredictedStockColumn_(sheet, updates, colIndex, field) {
  var i = 0;
  while (i < updates.length) {
    var startRow = updates[i].rowIndex + 1; // sheet is 1-based; values rowIndex is 0-based
    var block = [[updates[i][field]]];
    i++;
    while (i < updates.length && updates[i].rowIndex === updates[i - 1].rowIndex + 1) {
      block.push([updates[i][field]]);
      i++;
    }
    sheet.getRange(startRow, colIndex + 1, block.length, 1).setValues(block);
  }
}

function handlePendingSales_() {
  return handlePendingExport_('Sales', selectPendingSales, 'sales', 'Sales to Access');
}

function handleMarkSalesSynced_(body) {
  return handleMarkExportSynced_(body, 'Sales', resolveSalesMarks, 'Sales to Access');
}

function handlePendingCulls_() {
  return handlePendingExport_('Culls', selectPendingCulls, 'culls', 'Culls to Access');
}

function handleMarkCullsSynced_(body) {
  return handleMarkExportSynced_(body, 'Culls', resolveCullMarks, 'Culls to Access');
}

function handlePendingPrintLabels_() {
  return handlePendingExport_('PrintQueue', selectPendingPrintLabels, 'printLabels', 'Print labels to Access');
}

function handleMarkPrintLabelsSynced_(body) {
  return handleMarkExportSynced_(body, 'PrintQueue', resolvePrintLabelMarks, 'Print labels to Access');
}

function handlePendingRepots_() {
  return handlePendingExport_('Repots', selectPendingRepots, 'repots', 'Repots to Access');
}

function handleMarkRepotsSynced_(body) {
  return handleMarkExportSynced_(body, 'Repots', resolveRepotMarks, 'Repots to Access');
}

function handlePendingExport_(sheetName, selectFn, resultKey, syncEvent) {
  return withDocumentLock_(function () {
    var sheet = SpreadsheetApp.getActive().getSheetByName(sheetName);
    if (!sheet) return json_({ ok: false, error: 'No "' + sheetName + '" sheet found' });
    var values = sheet.getDataRange().getValues();
    var items = selectFn(values);
    recordSync_(syncEvent, 'Sheet → Access', items.length + ' pending', '');
    var resp = { ok: true, count: items.length };
    resp[resultKey] = items;
    return json_(resp);
  });
}

function handleMarkExportSynced_(body, sheetName, resolveFn, syncEvent) {
  if (!body.keys) return json_({ ok: false, error: 'Missing keys' });

  return withDocumentLock_(function () {
    var sheet = SpreadsheetApp.getActive().getSheetByName(sheetName);
    if (!sheet) return json_({ ok: false, error: 'No "' + sheetName + '" sheet found' });
    var values = sheet.getDataRange().getValues();
    var statusCol = salesColIndex(values[0], 'sync_status');
    if (statusCol < 0) return json_({ ok: false, error: 'No sync_status column' });

    var marks = resolveFn(values, body.keys);
    applyExportMarks_(sheet, values, marks, statusCol);
    recordSync_(syncEvent, 'Access → Sheet', 'marked ' + marks.length, '');
    return json_({ ok: true, marked: marks.length });
  });
}

/** Batch-write sync_status updates and optional plant-field enrichment for unknown rows. */
function applyExportMarks_(sheet, values, marks, statusCol) {
  if (!marks.length) return;
  var header = values[0];
  var iName = headerColIndex(header, 'name');
  var colByField = {};
  PLANT_ENRICHMENT_FIELDS.forEach(function (f) {
    colByField[f] = headerColIndex(header, f);
  });

  marks.sort(function (a, b) { return a.rowIndex - b.rowIndex; });
  var i = 0;
  while (i < marks.length) {
    var startRow = marks[i].rowIndex + 1;
    var statusValues = [[marks[i].status]];
    i++;
    while (i < marks.length && marks[i].rowIndex === marks[i - 1].rowIndex + 1) {
      statusValues.push([marks[i].status]);
      i++;
    }
    sheet.getRange(startRow, statusCol + 1, statusValues.length, 1).setValues(statusValues);
  }

  marks.forEach(function (mark) {
    if (!mark.enrichment || iName < 0 || !isUnknownPlantName(values[mark.rowIndex][iName])) return;
    PLANT_ENRICHMENT_FIELDS.forEach(function (f) {
      var col = colByField[f];
      if (col >= 0 && mark.enrichment[f] !== undefined) {
        sheet.getRange(mark.rowIndex + 1, col + 1).setValue(mark.enrichment[f]);
      }
    });
  });
}

/** Set a single 0-based column of an append range to plain-text format (no-op if the column is absent). */
function forceTextColumn_(sheet, startRow, numRows, colIndex) {
  if (colIndex < 0) return;
  sheet.getRange(startRow, colIndex + 1, numRows, 1).setNumberFormat('@');
}

function sheetHeaderRow_(sheet) {
  var lastCol = sheet.getLastColumn();
  return lastCol < 1 ? [] : sheet.getRange(1, 1, 1, lastCol).getValues()[0];
}

function getOrCreateExportSheet_(name, header) {
  var ss = SpreadsheetApp.getActive();
  var sheet = ss.getSheetByName(name);
  var fullHeader = ensureSyncStatusColumn(header);
  if (!sheet) {
    sheet = ss.insertSheet(name);
    sheet.getRange(1, 1, 1, fullHeader.length).setValues([fullHeader]);
  } else if (sheet.getLastRow() === 0) {
    sheet.getRange(1, 1, 1, fullHeader.length).setValues([fullHeader]);
  } else {
    provisionSyncStatusColumn_(sheet);
  }
  return sheet;
}

/** Append sync_status as the last header cell when an existing tab is missing it. */
function provisionSyncStatusColumn_(sheet) {
  var lastCol = sheet.getLastColumn();
  if (lastCol < 1) return;
  var headerRow = sheet.getRange(1, 1, 1, lastCol).getValues()[0];
  var ensured = ensureSyncStatusColumn(headerRow);
  if (ensured.length > headerRow.length) {
    sheet.getRange(1, ensured.length).setValue('sync_status');
  }
}

function stampPending_(sheet, startRow, numRows, statusCol) {
  if (statusCol < 0) return;
  var pending = [];
  for (var i = 0; i < numRows; i++) pending.push(['Pending']);
  sheet.getRange(startRow, statusCol + 1, numRows, 1).setValues(pending);
}

/**
 * Insert one history row at the top of the "SyncStatus" sheet (newest first), keeping at
 * most 500 data rows by deleting oldest rows from the bottom. Existing rows are left in
 * place (shifted down) — never wiped or rewritten. Wrapped in try/catch so a logging
 * hiccup can never fail the actual sync. Callers inside handleReplacePlants_/
 * handleAppendSales_ already hold the document lock; handleGetPlants_ calls it lock-free
 * (rare, benign). devicePrefix is set when a device is a party; blank for Access↔Sheet.
 */
function recordSync_(event, direction, detail, devicePrefix) {
  try {
    var ss = SpreadsheetApp.getActive();
    var sheet = ss.getSheetByName('SyncStatus');
    var cols = SYNC_STATUS_HISTORY_HEADER.length;
    if (!sheet) {
      sheet = ss.insertSheet('SyncStatus');
      sheet.getRange(1, 1, 1, cols).setValues([SYNC_STATUS_HISTORY_HEADER]);
      sheet.setFrozenRows(1);
    }
    sheet.insertRows(2, 1);
    var when = Utilities.formatDate(new Date(), ss.getSpreadsheetTimeZone(), 'dd/MM/yyyy HH:mm:ss');
    sheet.getRange(2, 1, 1, cols).setValues([
      buildSyncStatusHistoryRow(event, direction, when, detail, devicePrefix),
    ]);
    var excess = sheet.getLastRow() - 501; // header + 500 data rows
    if (excess > 0) {
      sheet.deleteRows(502, excess);
    }
  } catch (e) {
    console.error(e);
  }
}

function json_(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}
