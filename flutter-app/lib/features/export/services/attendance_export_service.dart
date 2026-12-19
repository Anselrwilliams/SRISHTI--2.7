import 'dart:convert';
import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/services/supabase_service.dart';
import '../models/attendance_export_row.dart';

/// Result of an attendance export operation.
class AttendanceExportResult {
  final bool success;
  final bool isEmpty;
  final int recordCount;
  final String? filePath;
  final String message;

  const AttendanceExportResult._({
    required this.success,
    this.isEmpty = false,
    this.recordCount = 0,
    this.filePath,
    required this.message,
  });

  factory AttendanceExportResult.exported({
    required int recordCount,
    required String filePath,
    required AttendanceExportFormat format,
  }) {
    final ext = format == AttendanceExportFormat.csv ? 'CSV' : 'Excel';
    return AttendanceExportResult._(
      success: true,
      recordCount: recordCount,
      filePath: filePath,
      message: 'Exported $recordCount attendance record(s) to $ext.',
    );
  }

  factory AttendanceExportResult.empty(String message) {
    return AttendanceExportResult._(
      success: false,
      isEmpty: true,
      message: message,
    );
  }

  factory AttendanceExportResult.error(String message) {
    return AttendanceExportResult._(
      success: false,
      message: message,
    );
  }
}

typedef ExportSnapshotCreator = Future<String> Function(
  String exportType,
  String? eventId,
);

typedef ExportSnapshotPageFetcher = Future<List<Map<String, dynamic>>> Function(
  String snapshotId,
  int limit,
  int lastOrdinal,
);

typedef FileSharer = Future<void> Function(String filePath, String subject);

/// Service handling materialized backend export snapshots, keyset pagination,
/// deduplication, RFC 4180 CSV generation, Excel (.xlsx) generation, and sharing.
class AttendanceExportService {
  static const int defaultPageSize = 500;
  static const int maxPageSize = 1000;

  static int _normalizePageSize(int pageSize) {
    if (pageSize < 1) {
      throw ArgumentError.value(
        pageSize,
        'pageSize',
        'Page size must be at least 1.',
      );
    }
    return pageSize > maxPageSize ? maxPageSize : pageSize;
  }

  final SupabaseService _supabaseService;
  @visibleForTesting
  final ExportSnapshotCreator? snapshotCreatorOverride;
  @visibleForTesting
  final ExportSnapshotPageFetcher? arrivalsFetcherOverride;
  @visibleForTesting
  final ExportSnapshotPageFetcher? eventAttendanceFetcherOverride;
  @visibleForTesting
  final FileSharer? fileSharerOverride;
  @visibleForTesting
  final Future<Directory> Function()? tempDirOverride;

  bool _isExporting = false;

  AttendanceExportService({
    SupabaseService? supabaseService,
    this.snapshotCreatorOverride,
    this.arrivalsFetcherOverride,
    this.eventAttendanceFetcherOverride,
    this.fileSharerOverride,
    this.tempDirOverride,
  }) : _supabaseService = supabaseService ?? SupabaseService.instance;

  bool get isExporting => _isExporting;

  /// Exports Fest Gate Arrivals (`public.arrival_checkins`) for `registration` & `admin`.
  Future<AttendanceExportResult> exportArrivals({
    required AttendanceExportFormat format,
    int pageSize = defaultPageSize,
  }) async {
    if (_isExporting) {
      return AttendanceExportResult.error(
        'An export is already in progress. Please wait.',
      );
    }
    _isExporting = true;
    try {
      final rows = await fetchAllArrivalRows(pageSize: pageSize);
      if (rows.isEmpty) {
        return AttendanceExportResult.empty(
          'No checked-in festival arrivals found to export.',
        );
      }

      final bytes = format == AttendanceExportFormat.csv
          ? utf8.encode(buildArrivalsCsv(rows))
          : buildArrivalsXlsx(rows);

      final file = await _writeTempFile(
        prefix: 'srishti_fest_arrivals',
        format: format,
        bytes: bytes,
      );

      await _shareFile(file.path, 'SRISHTI 2.7 — Festival Arrivals Attendance');
      return AttendanceExportResult.exported(
        recordCount: rows.length,
        filePath: file.path,
        format: format,
      );
    } on PostgrestException catch (e) {
      debugPrint(
        'AttendanceExportService.exportArrivals PostgrestException: '
        'code=${e.code}, message=${e.message}',
      );
      return AttendanceExportResult.error(_friendlyPostgrestError(e));
    } on SocketException {
      return AttendanceExportResult.error(
        'Network error while fetching attendance records.',
      );
    } catch (e) {
      debugPrint('AttendanceExportService.exportArrivals error: ${e.runtimeType}');
      return AttendanceExportResult.error(
        'Could not export attendance records. Please try again.',
      );
    } finally {
      _isExporting = false;
    }
  }

  /// Exports Event Attendance (`public.event_attendance`) for `event_staff` & `admin`.
  Future<AttendanceExportResult> exportEventAttendance({
    String? eventId,
    String? eventLabel,
    required AttendanceExportFormat format,
    int pageSize = defaultPageSize,
  }) async {
    if (_isExporting) {
      return AttendanceExportResult.error(
        'An export is already in progress. Please wait.',
      );
    }
    _isExporting = true;
    try {
      final rows = await fetchAllEventAttendanceRows(
        eventId: eventId,
        pageSize: pageSize,
      );
      if (rows.isEmpty) {
        return AttendanceExportResult.empty(
          eventLabel != null && eventLabel.isNotEmpty
              ? 'No checked-in participants recorded yet for $eventLabel.'
              : 'No checked-in event attendance records found to export.',
        );
      }

      final bytes = format == AttendanceExportFormat.csv
          ? utf8.encode(buildEventAttendanceCsv(rows))
          : buildEventAttendanceXlsx(rows);

      final safeSlug = (eventLabel ?? 'all_events')
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
          .replaceAll(RegExp(r'^_+|_+$'), '');
      final file = await _writeTempFile(
        prefix: 'srishti_attendance_${safeSlug.isEmpty ? 'events' : safeSlug}',
        format: format,
        bytes: bytes,
      );

      final subject = eventLabel != null && eventLabel.isNotEmpty
          ? 'SRISHTI 2.7 — $eventLabel Attendance'
          : 'SRISHTI 2.7 — Event Attendance';
      await _shareFile(file.path, subject);

      return AttendanceExportResult.exported(
        recordCount: rows.length,
        filePath: file.path,
        format: format,
      );
    } on PostgrestException catch (e) {
      debugPrint(
        'AttendanceExportService.exportEventAttendance PostgrestException: '
        'code=${e.code}, message=${e.message}',
      );
      return AttendanceExportResult.error(_friendlyPostgrestError(e));
    } on SocketException {
      return AttendanceExportResult.error(
        'Network error while fetching attendance records.',
      );
    } catch (e) {
      debugPrint(
        'AttendanceExportService.exportEventAttendance error: ${e.runtimeType}',
      );
      return AttendanceExportResult.error(
        'Could not export attendance records. Please try again.',
      );
    } finally {
      _isExporting = false;
    }
  }

  /// Creates one materialized snapshot and retrieves all arrival rows using
  /// keyset (`row_ordinal`) pagination, deduplicating by `participantId`.
  @visibleForTesting
  Future<List<ArrivalExportRow>> fetchAllArrivalRows({
    int pageSize = defaultPageSize,
  }) async {
    final effectivePageSize = _normalizePageSize(pageSize);
    final creator = snapshotCreatorOverride ?? _defaultSnapshotCreator;
    final snapshotId = await creator('arrivals', null);
    final fetcher = arrivalsFetcherOverride ?? _defaultArrivalsFetcher;
    final seenParticipantIds = <String>{};
    final allRows = <ArrivalExportRow>[];

    int lastOrdinal = 0;
    while (true) {
      final batch = await fetcher(snapshotId, effectivePageSize, lastOrdinal);
      if (batch.isEmpty) {
        break;
      }
      int batchMaxOrdinal = lastOrdinal;
      for (final raw in batch) {
        final ordinal = int.tryParse(raw['row_ordinal']?.toString() ?? '');
        if (ordinal != null && ordinal > batchMaxOrdinal) {
          batchMaxOrdinal = ordinal;
        }
        final row = ArrivalExportRow.fromMap(raw);
        final key = row.participantId.isNotEmpty
            ? row.participantId
            : '${row.participantCode}::${row.participantName}';
        if (seenParticipantIds.add(key)) {
          allRows.add(row);
        }
      }
      if (batch.length < effectivePageSize) {
        break;
      }
      lastOrdinal =
          batchMaxOrdinal > lastOrdinal ? batchMaxOrdinal : lastOrdinal + batch.length;
    }
    return allRows;
  }

  /// Creates one materialized snapshot and retrieves all event attendance rows
  /// using keyset (`row_ordinal`) pagination, deduplicating by `(participantId, eventId)`.
  @visibleForTesting
  Future<List<EventAttendanceExportRow>> fetchAllEventAttendanceRows({
    String? eventId,
    int pageSize = defaultPageSize,
  }) async {
    final effectivePageSize = _normalizePageSize(pageSize);
    final creator = snapshotCreatorOverride ?? _defaultSnapshotCreator;
    final snapshotId = await creator('event_attendance', eventId);
    final fetcher =
        eventAttendanceFetcherOverride ?? _defaultEventAttendanceFetcher;
    final seenKeys = <String>{};
    final allRows = <EventAttendanceExportRow>[];

    int lastOrdinal = 0;
    while (true) {
      final batch = await fetcher(snapshotId, effectivePageSize, lastOrdinal);
      if (batch.isEmpty) {
        break;
      }
      int batchMaxOrdinal = lastOrdinal;
      for (final raw in batch) {
        final ordinal = int.tryParse(raw['row_ordinal']?.toString() ?? '');
        if (ordinal != null && ordinal > batchMaxOrdinal) {
          batchMaxOrdinal = ordinal;
        }
        final row = EventAttendanceExportRow.fromMap(raw);
        final pKey = row.participantId.isNotEmpty
            ? row.participantId
            : row.participantCode;
        final eKey = row.eventId.isNotEmpty ? row.eventId : row.eventCode;
        final composite = '$pKey::$eKey';
        if (seenKeys.add(composite)) {
          allRows.add(row);
        }
      }
      if (batch.length < effectivePageSize) {
        break;
      }
      lastOrdinal =
          batchMaxOrdinal > lastOrdinal ? batchMaxOrdinal : lastOrdinal + batch.length;
    }
    return allRows;
  }

  Future<String> _defaultSnapshotCreator(
    String exportType,
    String? eventId,
  ) async {
    if (!_supabaseService.isInitialized) {
      throw StateError('Supabase is not initialized');
    }
    final res = await _supabaseService.client.rpc(
      'fn_create_export_snapshot',
      params: {
        'p_export_type': exportType,
        'p_event_id': eventId,
      },
    );
    final snapshotId = res?.toString().trim() ?? '';
    if (snapshotId.isEmpty) {
      throw StateError('Empty export snapshot ID returned from database');
    }
    return snapshotId;
  }

  Future<List<Map<String, dynamic>>> _defaultArrivalsFetcher(
    String snapshotId,
    int limit,
    int lastOrdinal,
  ) async {
    if (!_supabaseService.isInitialized) {
      throw StateError('Supabase is not initialized');
    }
    final res = await _supabaseService.client.rpc(
      'fn_export_arrival_checkins',
      params: {
        'p_snapshot_id': snapshotId,
        'p_limit': limit,
        'p_last_ordinal': lastOrdinal,
      },
    );
    return List<Map<String, dynamic>>.from(res as List);
  }

  Future<List<Map<String, dynamic>>> _defaultEventAttendanceFetcher(
    String snapshotId,
    int limit,
    int lastOrdinal,
  ) async {
    if (!_supabaseService.isInitialized) {
      throw StateError('Supabase is not initialized');
    }
    final res = await _supabaseService.client.rpc(
      'fn_export_event_attendance',
      params: {
        'p_snapshot_id': snapshotId,
        'p_limit': limit,
        'p_last_ordinal': lastOrdinal,
      },
    );
    return List<Map<String, dynamic>>.from(res as List);
  }

  static int _fileSequence = 0;

  Future<File> _writeTempFile({
    required String prefix,
    required AttendanceExportFormat format,
    required List<int> bytes,
  }) async {
    final dir = tempDirOverride != null
        ? await tempDirOverride!()
        : await getTemporaryDirectory();
    final now = DateTime.now();
    final seq = _fileSequence++;
    final stamp = '${now.year}${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}_'
        '${now.millisecond.toString().padLeft(3, '0')}_$seq';
    final ext = format == AttendanceExportFormat.csv ? 'csv' : 'xlsx';
    final file = File('${dir.path}/${prefix}_$stamp.$ext');
    return await file.writeAsBytes(bytes, flush: true);
  }

  Future<void> _shareFile(String filePath, String subject) async {
    if (fileSharerOverride != null) {
      await fileSharerOverride!(filePath, subject);
      return;
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(filePath)],
        subject: subject,
      ),
    );
  }

  String _friendlyPostgrestError(PostgrestException e) {
    if (e.code == 'P0001' || e.message.contains('SNAPSHOT_EXPIRED')) {
      return 'Export snapshot expired before download completed. Please tap export again.';
    }
    if (e.code == '22023' || e.message.contains('INVALID_PARAMETER')) {
      return 'Please select an event before exporting event attendance.';
    }
    if (e.code == '28000' ||
        e.code == '28001' ||
        e.code == '28002' ||
        e.code == '28003' ||
        e.code == '42501') {
      return 'You do not have permission to export this attendance data.';
    }
    return 'Database error while exporting attendance (${e.code ?? 'unknown'}).';
  }

  // ---------------------------------------------------------------------------
  // CSV & Excel Builders (Pure & Unit-Testable)
  // ---------------------------------------------------------------------------

  /// Neutralizes spreadsheet formula injection by prefixing a leading single
  /// quote (`'`) when a cell begins with `=`, `+`, `-`, `@`, `\t`, or `\r`,
  /// or when any of `=`, `+`, `-`, `@` follows leading whitespace/control chars.
  static String neutralizeCsvFormula(String value) {
    if (value.isEmpty) return value;

    final firstCode = value.codeUnitAt(0);
    if (firstCode == 0x09 /* \t */ || firstCode == 0x0D /* \r */) {
      return "'$value";
    }

    int idx = 0;
    while (idx < value.length && value.codeUnitAt(idx) <= 0x20) {
      idx++;
    }
    if (idx < value.length) {
      final ch = value[idx];
      if (ch == '=' || ch == '+' || ch == '-' || ch == '@') {
        return "'$value";
      }
    }
    return value;
  }

  /// Neutralizes formula injection and escapes a single CSV field per RFC 4180.
  static String escapeCsvField(String value) {
    final safe = neutralizeCsvFormula(value);
    final needsQuoting = safe.contains(',') ||
        safe.contains('"') ||
        safe.contains('\n') ||
        safe.contains('\r');
    if (!needsQuoting) return safe;
    final escaped = safe.replaceAll('"', '""');
    return '"$escaped"';
  }

  static String _buildCsv(List<String> headers, List<List<String>> rows) {
    final buf = StringBuffer('\uFEFF'); // UTF-8 BOM for Excel compatibility
    buf.writeln(headers.map(escapeCsvField).join(','));
    for (final row in rows) {
      buf.writeln(row.map(escapeCsvField).join(','));
    }
    return buf.toString();
  }

  static String buildArrivalsCsv(List<ArrivalExportRow> rows) {
    return _buildCsv(
      ArrivalExportRow.headers,
      rows.map((r) => r.toCells()).toList(),
    );
  }

  static String buildEventAttendanceCsv(List<EventAttendanceExportRow> rows) {
    return _buildCsv(
      EventAttendanceExportRow.headers,
      rows.map((r) => r.toCells()).toList(),
    );
  }

  static List<int> _buildXlsx({
    required String sheetName,
    required List<String> headers,
    required List<List<String>> rows,
  }) {
    final excel = Excel.createExcel();
    final defaultSheet = excel.getDefaultSheet();
    final sheet = excel[sheetName];
    if (defaultSheet != null && defaultSheet != sheetName) {
      excel.delete(defaultSheet);
    }

    sheet.appendRow(headers.map((h) => TextCellValue(h)).toList());
    for (final row in rows) {
      sheet.appendRow(row.map((c) => TextCellValue(c)).toList());
    }

    final encoded = excel.encode();
    if (encoded == null) {
      throw StateError('Failed to encode Excel workbook');
    }
    return encoded;
  }

  static List<int> buildArrivalsXlsx(List<ArrivalExportRow> rows) {
    return _buildXlsx(
      sheetName: 'Fest Arrivals',
      headers: ArrivalExportRow.headers,
      rows: rows.map((r) => r.toCells()).toList(),
    );
  }

  static List<int> buildEventAttendanceXlsx(
    List<EventAttendanceExportRow> rows,
  ) {
    return _buildXlsx(
      sheetName: 'Event Attendance',
      headers: EventAttendanceExportRow.headers,
      rows: rows.map((r) => r.toCells()).toList(),
    );
  }
}
