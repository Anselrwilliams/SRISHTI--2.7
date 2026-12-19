import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:srishti_volunteer/features/export/models/attendance_export_row.dart';
import 'package:srishti_volunteer/features/export/services/attendance_export_service.dart';
import 'package:srishti_volunteer/features/export/widgets/attendance_export_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('AttendanceExportService CSV & Excel generation', () {
    test('1. builds RFC 4180 CSV with commas, quotes, and newlines escaped', () {
      final rows = [
        const ArrivalExportRow(
          participantId: 'p-1',
          participantCode: 'SRI27-1001',
          participantName: 'Asha "Ace", Nair',
          email: 'asha@example.com',
          phone: '9876543210',
          college: 'St. Thomas College,\nThrissur',
          department: 'CS',
          year: '2027',
          checkinStatus: 'Checked In',
          arrivalTimestamp: '2027-01-08 09:15:00',
          checkinSource: 'qr',
          registeredEvents: 'SRI27-CODE, SRI27-RELAY',
        ),
      ];

      final csv = AttendanceExportService.buildArrivalsCsv(rows);
      expect(csv.startsWith('\uFEFF'), isTrue);
      expect(csv, contains('Participant Code,Participant Name,Email,Phone'));
      expect(csv, contains('"Asha ""Ace"", Nair"'));
      expect(csv, contains('"St. Thomas College,\nThrissur"'));
      expect(csv, contains('"SRI27-CODE, SRI27-RELAY"'));
    });

    test('1b. neutralizes CSV formula injection (=, +, -, @, leading whitespace/control) in arrival CSV', () {
      final rows = [
        const ArrivalExportRow(
          participantId: 'p-inj-1',
          participantCode: 'SRI27-1099',
          participantName: '=CMD|" /C calc"!A0',
          email: 'normal@example.com',
          phone: '+919876543210',
          college: '-1+1',
          department: '@SUM(A1:A2)',
          year: '  =2+2',
          checkinStatus: 'Checked In',
          arrivalTimestamp: '2027-01-08 09:15:00',
          checkinSource: 'qr',
          registeredEvents: '\t=HYPERLINK("http://evil")',
        ),
        const ArrivalExportRow(
          participantId: 'p-inj-2',
          participantCode: 'SRI27-1100',
          participantName: '\n+1+1',
          email: 'asha@example.com',
          phone: '9876543210',
          college: '\r@SUM(1,2)',
          department: 'CS',
          year: '2027',
          checkinStatus: 'Checked In',
          arrivalTimestamp: '2027-01-08 09:20:00',
          checkinSource: 'qr',
          registeredEvents: 'SRI27-CODE',
        ),
      ];

      final csv = AttendanceExportService.buildArrivalsCsv(rows);
      expect(csv, contains('"\'=CMD|"" /C calc""!A0"'));
      expect(csv, contains("'+919876543210"));
      expect(csv, contains("'-1+1"));
      expect(csv, contains("'@SUM(A1:A2)"));
      expect(csv, contains("'  =2+2"));
      expect(csv, contains('"\'\t=HYPERLINK(""http://evil"")"'));
      expect(csv, contains('"\'\n+1+1"'));
      expect(csv, contains('"\'\r@SUM(1,2)"'));
      // Normal values remain unchanged
      expect(csv, contains(',normal@example.com,'));
      expect(csv, contains(',asha@example.com,9876543210,'));
      expect(csv, contains(',CS,2027,Checked In,2027-01-08 09:20:00,qr,SRI27-CODE'));
    });

    test('1c. neutralizes CSV formula injection in event-attendance CSV including team members', () {
      final row = EventAttendanceExportRow.fromMap({
        'participant_id': 'p-inj-3',
        'event_id': 'ev-1',
        'participant_code': 'SRI27-1101',
        'participant_name': '=1+1',
        'email': 'team@example.com',
        'phone': '9988776655',
        'college': ' + College',
        'department': 'CS',
        'year': '2027',
        'event_code': 'SRI27-CODE',
        'event_name': '@EventName',
        'checkin_status': 'Checked In',
        'checked_in_at': '2027-01-08T09:30:00Z',
        'checkin_source': 'qr',
        'registration_type': 'team',
        'team_members': [
          {'name': '-EvilMate', 'phone': '9111111111'},
        ],
      });

      final csv = AttendanceExportService.buildEventAttendanceCsv([row]);
      expect(csv, contains("'=1+1,team@example.com,9988776655,' + College"));
      expect(csv, contains("'@EventName,Checked In"));
      expect(csv, contains("'-EvilMate (9111111111)"));
    });

    test('2. builds valid Excel (.xlsx) workbook for Event Attendance with team members', () {
      final row = EventAttendanceExportRow.fromMap({
        'participant_id': 'p-2',
        'event_id': 'ev-relay',
        'participant_code': 'SRI27-1002',
        'participant_name': 'Rahul Menon',
        'email': 'rahul@example.com',
        'phone': '9988776655',
        'college': 'Govt Engineering College',
        'department': 'CSE',
        'year': '2027',
        'event_code': 'SRI27-RELAY',
        'event_name': 'RELAY CODING',
        'checkin_status': 'Checked In',
        'checked_in_at': '2027-01-08T09:30:00Z',
        'checkin_source': 'qr',
        'registration_type': 'team',
        'team_members': [
          {'name': 'Maya', 'phone': '9123456789', 'college': 'STC Thrissur', 'roll': 'CS22'},
        ],
      });

      final bytes = AttendanceExportService.buildEventAttendanceXlsx([row]);
      final decoded = Excel.decodeBytes(bytes);

      expect(decoded.tables.keys, contains('Event Attendance'));
      final sheet = decoded.tables['Event Attendance']!;
      expect(sheet.rows.length, 2);
      expect(
        sheet.rows.first.map((c) => c?.value.toString()).toList(),
        EventAttendanceExportRow.headers,
      );
      final dataRow = sheet.rows[1].map((c) => c?.value.toString()).toList();
      expect(dataRow[0], 'SRI27-1002');
      expect(dataRow[7], 'SRI27-RELAY');
      expect(dataRow[8], 'RELAY CODING');
      expect(dataRow[13], 'Maya (9123456789 / STC Thrissur / CS22)');
    });

    test('2b. formatTeamMembers handles college, missing college, roll, empty, and malformed inputs', () {
      expect(
        EventAttendanceExportRow.formatTeamMembers([
          {'name': 'Kiran', 'phone': '9000000001', 'college': 'GEC Thrissur'},
          {'name': 'Anu', 'phone': '9000000002', 'college': null},
          {'name': 'Leo', 'phone': null, 'roll': 'R12'},
          {'name': '  ', 'phone': '123'},
        ]),
        'Kiran (9000000001 / GEC Thrissur); Anu (9000000002); Leo (R12)',
      );
      expect(EventAttendanceExportRow.formatTeamMembers(null), '');
      expect(EventAttendanceExportRow.formatTeamMembers('[]'), '');
      expect(EventAttendanceExportRow.formatTeamMembers(''), '');
      expect(EventAttendanceExportRow.formatTeamMembers({'not': 'a list'}), '');
      expect(EventAttendanceExportRow.formatTeamMembers('{malformed'), '{malformed');
    });
  });

  group('AttendanceExportService materialized snapshot & keyset pagination (mocked RPCs)', () {
    const testSnapshotId = 'snap-1111-2222-3333-4444';

    test('3. creates exactly one snapshot and keyset-paginates arrivals with deduplication', () async {
      int snapshotCalls = 0;
      final seenSnapshots = <String>[];
      final seenLastOrdinals = <int>[];

      final service = AttendanceExportService(
        snapshotCreatorOverride: (exportType, eventId) async {
          snapshotCalls++;
          expect(exportType, 'arrivals');
          expect(eventId, isNull);
          return testSnapshotId;
        },
        arrivalsFetcherOverride: (snapshotId, limit, lastOrdinal) async {
          expect(limit, 3);
          seenSnapshots.add(snapshotId);
          seenLastOrdinals.add(lastOrdinal);
          if (lastOrdinal == 0) {
            return [
              {'row_ordinal': 1, 'participant_id': 'p-1', 'participant_code': 'SRI27-1001', 'participant_name': 'One'},
              {'row_ordinal': 2, 'participant_id': 'p-2', 'participant_code': 'SRI27-1002', 'participant_name': 'Two'},
              {'row_ordinal': 3, 'participant_id': 'p-3', 'participant_code': 'SRI27-1003', 'participant_name': 'Three'},
            ];
          }
          if (lastOrdinal == 3) {
            return [
              {'row_ordinal': 4, 'participant_id': 'p-2', 'participant_code': 'SRI27-1002', 'participant_name': 'Two Duplicate'},
              {'row_ordinal': 5, 'participant_id': 'p-4', 'participant_code': 'SRI27-1004', 'participant_name': 'Four'},
            ];
          }
          return [];
        },
      );

      final rows = await service.fetchAllArrivalRows(pageSize: 3);
      expect(snapshotCalls, 1);
      expect(seenSnapshots, [testSnapshotId, testSnapshotId]);
      expect(seenLastOrdinals, [0, 3]);
      expect(rows.map((r) => r.participantId).toList(), ['p-1', 'p-2', 'p-3', 'p-4']);
    });

    test('4. materialized snapshot ignores inserts, updates, and deletes after snapshot creation', () async {
      final liveTable = <Map<String, dynamic>>[
        {'participant_id': 'p-1', 'event_id': 'ev-1', 'participant_code': 'SRI27-1001', 'participant_name': 'Alice'},
        {'participant_id': 'p-2', 'event_id': 'ev-1', 'participant_code': 'SRI27-1002', 'participant_name': 'Bob'},
        {'participant_id': 'p-3', 'event_id': 'ev-1', 'participant_code': 'SRI27-1003', 'participant_name': 'Charlie'},
      ];
      final materialized = <Map<String, dynamic>>[];

      int snapshotCalls = 0;
      final service = AttendanceExportService(
        snapshotCreatorOverride: (exportType, eventId) async {
          snapshotCalls++;
          for (var i = 0; i < liveTable.length; i++) {
            materialized.add({'row_ordinal': i + 1, ...liveTable[i]});
          }
          return testSnapshotId;
        },
        eventAttendanceFetcherOverride: (snapshotId, limit, lastOrdinal) async {
          expect(snapshotId, testSnapshotId);
          // Mutate live table between page 1 and page 2: insert, update, delete
          if (lastOrdinal == 2) {
            liveTable.add({'participant_id': 'p-4', 'event_id': 'ev-1', 'participant_code': 'SRI27-1004', 'participant_name': 'Inserted Late'});
            liveTable[0]['participant_name'] = 'Alice Mutated';
            liveTable.removeWhere((r) => r['participant_id'] == 'p-3');
          }
          return materialized
              .where((r) => (r['row_ordinal'] as int) > lastOrdinal)
              .take(limit)
              .toList();
        },
      );

      final rows = await service.fetchAllEventAttendanceRows(eventId: 'ev-1', pageSize: 2);
      expect(snapshotCalls, 1);
      expect(rows.map((r) => r.participantName).toList(), ['Alice', 'Bob', 'Charlie']);
    });

    test('5. handles expired snapshot (P0001) cleanly without silently creating a new snapshot', () async {
      int snapshotCalls = 0;
      final service = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async {
          snapshotCalls++;
          return testSnapshotId;
        },
        eventAttendanceFetcherOverride: (snapshotId, limit, lastOrdinal) async {
          if (lastOrdinal == 0) {
            return [
              {'row_ordinal': 1, 'participant_id': 'p-1', 'event_id': 'ev-1', 'participant_name': 'A'},
              {'row_ordinal': 2, 'participant_id': 'p-2', 'event_id': 'ev-1', 'participant_name': 'B'},
            ];
          }
          throw const PostgrestException(
            message: 'SNAPSHOT_EXPIRED: Export snapshot has expired. Please start a new export.',
            code: 'P0001',
          );
        },
      );

      final result = await service.exportEventAttendance(
        eventId: 'ev-1',
        format: AttendanceExportFormat.csv,
        pageSize: 2,
      );
      expect(snapshotCalls, 1);
      expect(result.success, isFalse);
      expect(result.message, contains('expired'));
      expect(service.isExporting, isFalse);
    });

    test('6. surfaces authorization errors for cross-user, wrong-role, and wrong-event access', () async {
      for (final code in ['28000', '28001', '28002', '28003']) {
        final service = AttendanceExportService(
          snapshotCreatorOverride: (_, _) async => throw PostgrestException(
            message: 'FORBIDDEN',
            code: code,
          ),
        );
        final res = await service.exportEventAttendance(
          eventId: 'other-event',
          format: AttendanceExportFormat.csv,
        );
        expect(res.success, isFalse);
        expect(res.message, contains('permission'));
        expect(service.isExporting, isFalse);
      }

      final invalidParamService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => throw const PostgrestException(
          message: 'INVALID_PARAMETER: event_id is required for event staff exports',
          code: '22023',
        ),
      );
      final paramRes = await invalidParamService.exportEventAttendance(
        eventId: null,
        format: AttendanceExportFormat.csv,
      );
      expect(paramRes.success, isFalse);
      expect(paramRes.message, contains('select an event'));
      expect(invalidParamService.isExporting, isFalse);
    });

    test('7. admin service can invoke both arrivals and event_attendance exports', () async {
      final createdTypes = <String>[];
      final tempDir = await Directory.systemTemp.createTemp('srishti_admin_export_');
      addTearDown(() => tempDir.delete(recursive: true));

      final service = AttendanceExportService(
        snapshotCreatorOverride: (exportType, eventId) async {
          createdTypes.add(exportType);
          return '$testSnapshotId-$exportType';
        },
        arrivalsFetcherOverride: (snapshotId, limit, lastOrdinal) async => [
          {'row_ordinal': 1, 'participant_id': 'p-1', 'participant_code': 'SRI27-1001', 'participant_name': 'A'},
        ],
        eventAttendanceFetcherOverride: (snapshotId, limit, lastOrdinal) async => [
          {'row_ordinal': 1, 'participant_id': 'p-1', 'event_id': 'ev-1', 'participant_code': 'SRI27-1001', 'participant_name': 'A', 'event_code': 'SRI27-CODE', 'event_name': 'Codex'},
        ],
        fileSharerOverride: (_, _) async {},
        tempDirOverride: () async => tempDir,
      );

      final arrRes = await service.exportArrivals(format: AttendanceExportFormat.csv);
      final arrRes2 = await service.exportArrivals(format: AttendanceExportFormat.csv);
      final evtRes = await service.exportEventAttendance(format: AttendanceExportFormat.xlsx);

      expect(arrRes.success, isTrue);
      expect(arrRes2.success, isTrue);
      expect(arrRes2.filePath, isNot(equals(arrRes.filePath)));
      expect(File(arrRes.filePath!).existsSync(), isTrue);
      expect(File(arrRes2.filePath!).existsSync(), isTrue);
      expect(evtRes.success, isTrue);
      expect(createdTypes, ['arrivals', 'arrivals', 'event_attendance']);
    });

    test('8. handles empty attendance list without writing or sharing a file', () async {
      bool shared = false;
      final tempDir = await Directory.systemTemp.createTemp('srishti_export_empty_');
      addTearDown(() => tempDir.delete(recursive: true));

      final service = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        arrivalsFetcherOverride: (_, _, _) async => [],
        fileSharerOverride: (_, _) async => shared = true,
        tempDirOverride: () async => tempDir,
      );

      final result = await service.exportArrivals(format: AttendanceExportFormat.csv);
      expect(result.success, isFalse);
      expect(result.isEmpty, isTrue);
      expect(shared, isFalse);
      expect(service.isExporting, isFalse);
    });

    test('9. surfaces network errors cleanly', () async {
      final netService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => throw const SocketException('Offline'),
      );
      final netRes = await netService.exportArrivals(format: AttendanceExportFormat.xlsx);
      expect(netRes.success, isFalse);
      expect(netRes.message, contains('Network error'));
      expect(netService.isExporting, isFalse);
    });

    test('9b. enforces defaultPageSize=500, maxPageSize=1000, clamping, and ArgumentError for both methods', () async {
      expect(AttendanceExportService.defaultPageSize, 500);
      expect(AttendanceExportService.maxPageSize, 1000);

      // 0 and negative page sizes throw ArgumentError
      final argService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        arrivalsFetcherOverride: (_, _, _) async => [],
        eventAttendanceFetcherOverride: (_, _, _) async => [],
      );
      await expectLater(
        () => argService.fetchAllArrivalRows(pageSize: 0),
        throwsArgumentError,
      );
      await expectLater(
        () => argService.fetchAllArrivalRows(pageSize: -5),
        throwsArgumentError,
      );
      await expectLater(
        () => argService.fetchAllEventAttendanceRows(eventId: 'ev-1', pageSize: 0),
        throwsArgumentError,
      );
      await expectLater(
        () => argService.fetchAllEventAttendanceRows(eventId: 'ev-1', pageSize: -1),
        throwsArgumentError,
      );

      // pageSize: 1 works for both arrivals & event attendance
      final oneArrService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        arrivalsFetcherOverride: (_, limit, lastOrdinal) async {
          expect(limit, 1);
          if (lastOrdinal == 0) {
            return [{'row_ordinal': 1, 'participant_id': 'p-1', 'participant_code': 'C1'}];
          }
          if (lastOrdinal == 1) {
            return [{'row_ordinal': 2, 'participant_id': 'p-2', 'participant_code': 'C2'}];
          }
          return [];
        },
      );
      final oneArr = await oneArrService.fetchAllArrivalRows(pageSize: 1);
      expect(oneArr, hasLength(2));

      final oneEvtService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        eventAttendanceFetcherOverride: (_, limit, lastOrdinal) async {
          expect(limit, 1);
          if (lastOrdinal == 0) {
            return [{'row_ordinal': 1, 'participant_id': 'p-1', 'event_id': 'ev-1'}];
          }
          return [];
        },
      );
      final oneEvt = await oneEvtService.fetchAllEventAttendanceRows(eventId: 'ev-1', pageSize: 1);
      expect(oneEvt, hasLength(1));

      // pageSize: 1000 works
      final kService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        arrivalsFetcherOverride: (_, limit, lastOrdinal) async {
          expect(limit, 1000);
          return lastOrdinal == 0
              ? [{'row_ordinal': 1, 'participant_id': 'p-1', 'participant_code': 'C1'}]
              : [];
        },
      );
      expect(await kService.fetchAllArrivalRows(pageSize: 1000), hasLength(1));

      // pageSize: 1500 is clamped to 1000 and retrieves all 1,500 records across 2 pages for both methods
      final arrivalLimits = <int>[];
      final arrival1500 = List.generate(
        1500,
        (i) => {
          'row_ordinal': i + 1,
          'participant_id': 'p-${i + 1}',
          'participant_code': 'SRI27-${i + 1}',
        },
      );
      final clampArrService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        arrivalsFetcherOverride: (_, limit, lastOrdinal) async {
          arrivalLimits.add(limit);
          final effectiveLimit = limit > 1000 ? 1000 : limit;
          return arrival1500
              .where((r) => (r['row_ordinal'] as int) > lastOrdinal)
              .take(effectiveLimit)
              .toList();
        },
      );
      final clampedArrRows = await clampArrService.fetchAllArrivalRows(pageSize: 1500);
      expect(clampedArrRows, hasLength(1500));
      expect(arrivalLimits, [1000, 1000]);

      final eventLimits = <int>[];
      final event1500 = List.generate(
        1500,
        (i) => {
          'row_ordinal': i + 1,
          'participant_id': 'p-${i + 1}',
          'event_id': 'ev-1',
          'participant_code': 'SRI27-${i + 1}',
        },
      );
      final clampEvtService = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => testSnapshotId,
        eventAttendanceFetcherOverride: (_, limit, lastOrdinal) async {
          eventLimits.add(limit);
          final effectiveLimit = limit > 1000 ? 1000 : limit;
          return event1500
              .where((r) => (r['row_ordinal'] as int) > lastOrdinal)
              .take(effectiveLimit)
              .toList();
        },
      );
      final clampedEvtRows = await clampEvtService.fetchAllEventAttendanceRows(
        eventId: 'ev-1',
        pageSize: 1500,
      );
      expect(clampedEvtRows, hasLength(1500));
      expect(eventLimits, [1000, 1000]);
    });
  });

  group('AttendanceExportButton widget', () {
    testWidgets('10. opens format chooser with CSV and Excel options', (tester) async {
      final service = AttendanceExportService(
        snapshotCreatorOverride: (_, _) async => 'snap-widget',
        arrivalsFetcherOverride: (_, _, _) async => [],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              actions: [
                AttendanceExportButton(
                  scope: AttendanceExportScope.arrivals,
                  exportService: service,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.byIcon(Icons.download_rounded));
      await tester.pumpAndSettle();

      expect(find.text('Export Attendance'), findsOneWidget);
      expect(find.text('CSV (.csv)'), findsOneWidget);
      expect(find.text('Excel (.xlsx)'), findsOneWidget);

      await tester.tap(find.text('CSV (.csv)'));
      await tester.pumpAndSettle();

      expect(find.text('No checked-in festival arrivals found to export.'), findsOneWidget);
    });
  });
}
