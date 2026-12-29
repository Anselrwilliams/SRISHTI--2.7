/**
 * SRISHTI 2.7 — Google Apps Script Live Attendance Backup (Festival Gate Arrivals)
 * Worksheet: Fest Check-ins (Columns A:I, Column I hidden UUID idempotency key)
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
      var sheet = ensureWorksheet(getSpreadsheet(), DEFAULT_WORKSHEET_NAME);

      var lastRow = sheet.getLastRow();
      var existingIdToRow = {};
      if (lastRow >= 2) {
        var existingValues = sheet.getRange(2, 9, lastRow - 1, 1).getValues();
        for (var i = 0; i < existingValues.length; i++) {
          var id = String(existingValues[i][0] || '').trim().toLowerCase();
          if (id) {
            existingIdToRow[id] = i + 2;
          }
        }
      }

      var updated = 0;
      var appended = 0;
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
        if (seenInBatch[arrivalId]) {
          continue;
        }
        seenInBatch[arrivalId] = true;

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
        ];
        if (rawValues.length !== EXPECTED_HEADERS.length) {
          return jsonResponse({ ok: false, error: 'Row at index ' + r + ' must have exactly 9 columns' });
        }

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
        ];

        var existingRowNum = existingIdToRow[arrivalId];
        if (existingRowNum) {
          var updateRange = sheet.getRange(existingRowNum, 1, 1, EXPECTED_HEADERS.length);
          updateRange.setNumberFormat('@');
          updateRange.setValues([sanitizedRow]);
          updated++;
        } else {
          var appendRange = sheet.getRange(nextRowNumber, 1, 1, EXPECTED_HEADERS.length);
          appendRange.setNumberFormat('@');
          appendRange.setValues([sanitizedRow]);
          existingIdToRow[arrivalId] = nextRowNumber;
          nextRowNumber++;
          appended++;
        }
      }

      sheet.hideColumns(9);
      return jsonResponse({ ok: true, updated: updated, appended: appended });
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

