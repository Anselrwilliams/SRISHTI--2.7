/**
 * SRISHTI 2.7 — Google Apps Script Live Attendance Backup (Festival Gate Arrivals)
 * Worksheet: Fest Check-ins (Columns A:J, Column I hidden UUID)
 * Row Identity: Composite (Column I: arrival_checkin_id, Column C: registration_id)
 *
 * Script Properties required (Project Settings -> Script Properties):
 *   - SYNC_SECRET: Shared random secret matching Supabase GOOGLE_APPS_SCRIPT_SECRET
 *   - SPREADSHEET_ID (optional): Target spreadsheet ID if standalone script
 *
 * Canonical HMAC-SHA256 signing format:
 *   canonical = `${timestamp}\n${nonce}\n${payload_json}`
 *   signature = lowercase hex HMAC-SHA256(SYNC_SECRET, UTF-8(canonical))
 *
 * Web App Deployment Settings:
 *   - Execute as: Me (anselrwilliams2106@gmail.com)
 *   - Who has access: Anyone
 */

var DEFAULT_WORKSHEET_NAME = 'Fest Check-ins';
var EXPECTED_HEADERS = [
  'Participant Name',
  'Participant ID',
  'Registration ID',
  'Event Name',
  'Team Name',
  'Check-in Date (IST)',
  'Check-in Time (IST)',
  'Check-in Method',
  'Arrival Check-in UUID',
  'Team Member Names',
];
var MAX_BATCH_SIZE = 100;
var MAX_CLOCK_SKEW_SECONDS = 300; // 5 minutes
var NONCE_TTL_SECONDS = 360; // 6 minutes
var UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function jsonResponse(obj) {
  return ContentService
    .createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}

function bytesToHex(bytes) {
  var hex = '';
  for (var i = 0; i < bytes.length; i++) {
    var v = (bytes[i] + 256) % 256;
    hex += (v < 16 ? '0' : '') + v.toString(16);
  }
  return hex;
}

function constantTimeEquals(a, b) {
  var sA = String(a || '');
  var sB = String(b || '');
  if (sA.length === 0 || sA.length !== sB.length) return false;
  var diff = 0;
  for (var i = 0; i < sA.length; i++) {
    diff |= sA.charCodeAt(i) ^ sB.charCodeAt(i);
  }
  return diff === 0;
}

function computeHmacHex(secret, canonical) {
  var sigBytes = Utilities.computeHmacSha256Signature(
    canonical,
    secret,
    Utilities.Charset.UTF_8,
  );
  return bytesToHex(sigBytes);
}

function sanitizeSheetCell(value) {
  var s = value === null || value === undefined ? '' : String(value);
  if (s.length === 0) return '';
  var first = s.charAt(0);
  if (
    first === '=' ||
    first === '+' ||
    first === '-' ||
    first === '@' ||
    first === '\t' ||
    first === '\r'
  ) {
    return "'" + s;
  }
  return s;
}

function getSpreadsheet() {
  var props = PropertiesService.getScriptProperties();
  var spreadsheetId = (props.getProperty('SPREADSHEET_ID') || '').trim();
  if (spreadsheetId) {
    return SpreadsheetApp.openById(spreadsheetId);
  }
  return SpreadsheetApp.getActiveSpreadsheet();
}

function ensureWorksheet(spreadsheet, worksheetName) {
  var sheet = spreadsheet.getSheetByName(worksheetName);
  if (!sheet) {
    sheet = spreadsheet.insertSheet(worksheetName);
  }
  var headerRange = sheet.getRange(1, 1, 1, EXPECTED_HEADERS.length);
  headerRange.setNumberFormat('@');
  headerRange.setValues([EXPECTED_HEADERS]);
  sheet.hideColumns(9); // Column I: Arrival Check-in UUID
  return sheet;
}

function makeCompositeKey(arrivalId, registrationId) {
  return String(arrivalId || '').trim().toLowerCase() + '|' + String(registrationId || '').trim().toLowerCase();
}

function doPost(e) {
  try {
    var props = PropertiesService.getScriptProperties();
    var secret = (props.getProperty('SYNC_SECRET') || '').trim();
    if (!secret) {
      return jsonResponse({ ok: false, error: 'SYNC_SECRET is not configured' });
    }

    if (!e || !e.postData || typeof e.postData.contents !== 'string') {
      return jsonResponse({ ok: false, error: 'Missing request body' });
    }

    var envelope;
    try {
      envelope = JSON.parse(e.postData.contents);
    } catch (_err) {
      return jsonResponse({ ok: false, error: 'Invalid JSON envelope' });
    }

    var timestamp = Number(envelope.timestamp);
    var nonce = typeof envelope.nonce === 'string' ? envelope.nonce.trim() : '';
    var payloadJson = typeof envelope.payload_json === 'string' ? envelope.payload_json : '';
    var signature = typeof envelope.signature === 'string' ? envelope.signature.trim().toLowerCase() : '';

    if (!Number.isFinite(timestamp) || !nonce || !payloadJson || !signature) {
      return jsonResponse({ ok: false, error: 'Missing authentication fields' });
    }

    var nowSeconds = Math.floor(Date.now() / 1000);
    if (Math.abs(nowSeconds - timestamp) > MAX_CLOCK_SKEW_SECONDS) {
      return jsonResponse({ ok: false, error: 'Expired or invalid timestamp' });
    }

    var canonical = String(Math.floor(timestamp)) + '\n' + nonce + '\n' + payloadJson;
    var expectedSig = computeHmacHex(secret, canonical);
    if (!constantTimeEquals(signature, expectedSig)) {
      return jsonResponse({ ok: false, error: 'Invalid signature' });
    }

    // Acquire lock before replay check and sheet mutation to avoid race conditions.
    var lock = LockService.getScriptLock();
    if (!lock.tryLock(10000)) {
      return jsonResponse({ ok: false, error: 'Lock timeout, please retry' });
    }

    try {
      var cache = CacheService.getScriptCache();
      var nonceKey = 'srishti_nonce_' + nonce;
      if (cache.get(nonceKey)) {
        return jsonResponse({ ok: false, error: 'Replayed request rejected' });
      }
      cache.put(nonceKey, '1', NONCE_TTL_SECONDS);

      var payload;
      try {
        payload = JSON.parse(payloadJson);
      } catch (_err) {
        return jsonResponse({ ok: false, error: 'Invalid payload_json' });
      }

      if (!payload || !Array.isArray(payload.rows)) {
        return jsonResponse({ ok: false, error: 'payload.rows must be an array' });
      }
      if (payload.rows.length > MAX_BATCH_SIZE) {
        return jsonResponse({ ok: false, error: 'Batch size exceeds limit' });
      }

      if (payload.worksheet !== undefined && payload.worksheet !== null) {
        if (typeof payload.worksheet !== 'string') {
          return jsonResponse({ ok: false, error: 'Invalid worksheet name' });
        }
        var requestedWorksheet = payload.worksheet.trim();
        if (requestedWorksheet && requestedWorksheet !== DEFAULT_WORKSHEET_NAME) {
          return jsonResponse({ ok: false, error: 'Unsupported worksheet name' });
        }
      }

      var columnJOnly = payload.update_only_column_j === true;
      var sheet = ensureWorksheet(getSpreadsheet(), DEFAULT_WORKSHEET_NAME);

      var lastRow = sheet.getLastRow();
      var compositeToRow = {};
      var legacyRowsByArrival = {};
      var eventRowsCountByArrival = {};

      if (lastRow >= 2) {
        var existingColC = sheet.getRange(2, 3, lastRow - 1, 1).getValues();
        var existingColI = sheet.getRange(2, 9, lastRow - 1, 1).getValues();
        for (var i = 0; i < existingColI.length; i++) {
          var arrId = String(existingColI[i][0] || '').trim().toLowerCase();
          if (!arrId) continue;
          var regCell = String(existingColC[i][0] || '').trim().toLowerCase();
          var rowNumber = i + 2;
          if (!UUID_RE.test(regCell)) {
            if (!legacyRowsByArrival[arrId]) legacyRowsByArrival[arrId] = [];
            legacyRowsByArrival[arrId].push(rowNumber);
          } else {
            compositeToRow[makeCompositeKey(arrId, regCell)] = rowNumber;
            eventRowsCountByArrival[arrId] = (eventRowsCountByArrival[arrId] || 0) + 1;
          }
        }
      }

      var updated = 0;
      var appended = 0;
      var skipped = 0;
      var nextRowNumber = Math.max(lastRow + 1, 2);
      var seenInBatch = {};

      for (var r = 0; r < payload.rows.length; r++) {
        var item = payload.rows[r];
        if (!item || typeof item !== 'object') {
          return jsonResponse({ ok: false, error: 'Invalid row object at index ' + r });
        }
        var arrivalId = String(item.arrival_checkin_id || '').trim().toLowerCase();
        if (!UUID_RE.test(arrivalId)) {
          return jsonResponse({ ok: false, error: 'Invalid arrival_checkin_id UUID at index ' + r });
        }

        var rawValues = Array.isArray(item.values) ? item.values : [
          item.participant_name,
          item.participant_code,
          item.registration_ids,
          item.event_names,
          item.team_name || '',
          item.checkin_date_ist,
          item.checkin_time_ist,
          item.checkin_method,
          arrivalId,
          item.team_member_names || '',
        ];
        if (rawValues.length === EXPECTED_HEADERS.length - 1) {
          rawValues = rawValues.concat([item.team_member_names || '']);
        }
        if (rawValues.length !== EXPECTED_HEADERS.length) {
          return jsonResponse({ ok: false, error: 'Row at index ' + r + ' must have 9 or 10 columns' });
        }

        var regId = String(rawValues[2] || '').trim().toLowerCase();
        var isLegacyNonUuidPayload = regId.length > 0 && !UUID_RE.test(regId);

        // Guard: never let a legacy non-UUID payload (e.g. participant code or comma list)
        // collapse existing event-wise rows.
        if (isLegacyNonUuidPayload && (eventRowsCountByArrival[arrivalId] || 0) > 0) {
          skipped++;
          continue;
        }

        var compositeKey = makeCompositeKey(arrivalId, regId);
        if (seenInBatch[compositeKey]) {
          continue;
        }
        seenInBatch[compositeKey] = true;

        var sanitizedRow = [
          sanitizeSheetCell(rawValues[0]),
          sanitizeSheetCell(rawValues[1]),
          sanitizeSheetCell(rawValues[2]),
          sanitizeSheetCell(rawValues[3]),
          sanitizeSheetCell(rawValues[4]),
          sanitizeSheetCell(rawValues[5]),
          sanitizeSheetCell(rawValues[6]),
          sanitizeSheetCell(rawValues[7]),
          arrivalId,
          sanitizeSheetCell(rawValues[9]),
        ];

        var exactRowNum = compositeToRow[compositeKey];

        if (columnJOnly) {
          // Strict composite match ONLY — never ambiguously overwrite multiple event rows.
          if (exactRowNum) {
            var colJRange = sheet.getRange(exactRowNum, 10, 1, 1);
            colJRange.setNumberFormat('@');
            colJRange.setValues([[sanitizedRow[9]]]);
            updated++;
          } else {
            skipped++;
          }
          continue;
        }

        if (exactRowNum) {
          var updateRange = sheet.getRange(exactRowNum, 1, 1, EXPECTED_HEADERS.length);
          updateRange.setNumberFormat('@');
          updateRange.setValues([sanitizedRow]);
          updated++;
        } else if (
          regId &&
          !isLegacyNonUuidPayload &&
          legacyRowsByArrival[arrivalId] &&
          legacyRowsByArrival[arrivalId].length > 0
        ) {
          // Convert legacy non-UUID row (blank, participant code, or comma list) in place.
          var convertRowNum = legacyRowsByArrival[arrivalId].shift();
          var convertRange = sheet.getRange(convertRowNum, 1, 1, EXPECTED_HEADERS.length);
          convertRange.setNumberFormat('@');
          convertRange.setValues([sanitizedRow]);
          compositeToRow[compositeKey] = convertRowNum;
          eventRowsCountByArrival[arrivalId] = (eventRowsCountByArrival[arrivalId] || 0) + 1;
          updated++;
        } else {
          var appendRange = sheet.getRange(nextRowNumber, 1, 1, EXPECTED_HEADERS.length);
          appendRange.setNumberFormat('@');
          appendRange.setValues([sanitizedRow]);
          compositeToRow[compositeKey] = nextRowNumber;
          if (regId && !isLegacyNonUuidPayload) {
            eventRowsCountByArrival[arrivalId] = (eventRowsCountByArrival[arrivalId] || 0) + 1;
          }
          nextRowNumber++;
          appended++;
        }
      }

      sheet.hideColumns(9);
      return jsonResponse(
        skipped > 0 || columnJOnly
          ? { ok: true, updated: updated, appended: appended, skipped: skipped }
          : { ok: true, updated: updated, appended: appended },
      );
    } finally {
      lock.releaseLock();
    }
  } catch (err) {
    return jsonResponse({
      ok: false,
      error: err && err.message ? String(err.message).slice(0, 200) : 'Unexpected Apps Script error',
    });
  }
}
