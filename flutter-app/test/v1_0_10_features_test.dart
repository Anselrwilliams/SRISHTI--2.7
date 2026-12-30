import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:srishti_volunteer/features/auth/models/volunteer_model.dart';
import 'package:srishti_volunteer/features/events/models/event_model.dart';
import 'package:srishti_volunteer/features/events/screens/event_detail_sheet.dart';
import 'package:srishti_volunteer/features/registration/models/spot_registration_draft.dart';
import 'package:srishti_volunteer/features/registration/models/team_member_model.dart';
import 'package:srishti_volunteer/features/registration/screens/spot_payment_screen.dart';
import 'package:srishti_volunteer/features/registration/screens/spot_registration_screen.dart';
import 'package:srishti_volunteer/features/registration/services/spot_registration_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeSpotService extends SpotRegistrationService {
  List<EventModel> events = [];
  Map<String, dynamic>? lastPayload;

  @override
  bool get isDatabaseReady => true;

  @override
  Future<List<EventModel>> getAvailableEvents() async => events;

  @override
  Future<FunctionResponse> invokeSpotRegisterFunction(
    Map<String, dynamic> payload,
  ) async {
    lastPayload = payload;
    return FunctionResponse(
      status: 200,
      data: {
        'success': true,
        'data': {
          'participant_id': 'p-1',
          'participant_code': 'SRI27-2001',
          'registration_id': 'r-1',
          'status': 'registered',
          'payment_status': 'verified',
        },
      },
    );
  }
}

void main() {
  const volunteer = VolunteerModel(
    id: 'vol-1',
    name: 'Test Coord',
    username: 'coord',
    role: 'registration',
    status: 'active',
  );

  group('v1.0.10 EventModel mappings, coordinators & nullable end_time', () {
    test('CodeRush (SRI27-CODE) and Codex (SRI27-RELAY) use authoritative mapping', () {
      final codeRush = EventModel.fromMap({
        'id': 'ev-code',
        'event_code': 'SRI27-CODE',
        'name': 'CODERUSH',
        'start_time': '09:00:00',
        'end_time': null,
        'venue': '1st Year Class and CS Lab',
        'registration_type': 'team',
        'min_team_size': 2,
        'max_team_size': 2,
        'registration_fee': 150,
        'coordinators': 'Anna & Meera',
      });
      final codex = EventModel.fromMap({
        'id': 'ev-relay',
        'event_code': 'SRI27-RELAY',
        'name': 'CODEX',
        'start_time': '13:30:00',
        'end_time': null,
        'venue': 'CS Lab (UG)',
        'registration_type': 'team',
        'min_team_size': 2,
        'max_team_size': 2,
        'registration_fee': 150,
        'coordinators': 'Haifa & Krishna',
      });

      expect(codeRush.time, '9:00 AM');
      expect(codeRush.endTime, isNull);
      expect(codeRush.effectiveCoordinators, 'Anna & Meera');
      expect(codeRush.effectiveMinTeamSize, 2);
      expect(codeRush.effectiveMaxTeamSize, 2);
      expect(codeRush.effectiveRegistrationFee, 150.0);

      expect(codex.time, '1:30 PM');
      expect(codex.endTime, isNull);
      expect(codex.effectiveCoordinators, 'Haifa & Krishna');
      expect(codex.effectiveMinTeamSize, 2);
      expect(codex.effectiveMaxTeamSize, 2);
      expect(codex.effectiveRegistrationFee, 150.0);
    });

    test('Fallback min/max & coordinators work with older v1.0.9 event payloads', () {
      final trace = EventModel.fromMap({
        'id': 'ev-trace',
        'event_code': 'SRI17-TRACE',
        'name': 'TRACEBOT',
        'start_time': '10:00:00',
        'registration_type': 'team',
      });
      final hunt = EventModel.fromMap({
        'id': 'ev-hunt',
        'event_code': 'SRI27-HUNT',
        'name': 'Hiest & Seek',
        'registration_type': 'team',
      });
      final quiz = EventModel.fromMap({
        'id': 'ev-quiz',
        'event_code': 'SRI27-QUIZ',
        'name': 'Inquizitive',
        'registration_type': 'team',
      });

      expect(trace.effectiveMinTeamSize, 1);
      expect(trace.effectiveMaxTeamSize, 5);
      expect(trace.effectiveCoordinators, 'Abhiram & Akash');

      expect(hunt.effectiveMinTeamSize, 5);
      expect(hunt.effectiveMaxTeamSize, 5);
      expect(hunt.effectiveCoordinators, 'Gift & Nandana');

      expect(quiz.effectiveMinTeamSize, 1);
      expect(quiz.effectiveMaxTeamSize, 2);
      expect(quiz.effectiveCoordinators, 'Sreyesh & Vandana');
    });

    testWidgets('EventDetailSheet renders coordinators and start time without end time', (tester) async {
      final ev = EventModel.fromMap({
        'id': 'ev-relay',
        'event_code': 'SRI27-RELAY',
        'name': 'CODEX',
        'start_time': '13:30:00',
        'end_time': null,
        'venue': 'CS Lab (UG)',
        'coordinators': 'Haifa & Krishna',
        'registration_type': 'team',
        'min_team_size': 2,
        'max_team_size': 2,
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EventDetailSheet(event: ev),
          ),
        ),
      );
      expect(find.text('Haifa & Krishna'), findsOneWidget);
      expect(find.text('1:30 PM'), findsOneWidget);
      expect(find.text('CS Lab (UG)'), findsOneWidget);
    });
  });

  group('v1.0.10 SpotRegistrationScreen same-college checkbox & team sizes', () {
    testWidgets('Same-college checkbox defaults checked, propagates leader edits, and preserves manual override', (tester) async {
      tester.view.physicalSize = const Size(800, 2200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = _FakeSpotService();
      service.events = [
        EventModel.fromMap({
          'id': 'ev-trace',
          'event_code': 'SRI17-TRACE',
          'name': 'TRACEBOT',
          'registration_type': 'both',
          'min_team_size': 1,
          'max_team_size': 5,
          'registration_fee': 250,
        }),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: SpotRegistrationScreen(
            volunteer: volunteer,
            spotRegistrationService: service,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Enter leader college
      await tester.enterText(
        find.widgetWithText(TextFormField, 'College / Institution *').first,
        'St. Thomas College',
      );

      // Add Member #2 and Member #3
      await tester.tap(find.text('Add Member'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add Member'));
      await tester.pumpAndSettle();

      // Uncheck Member #3 and enter manual college
      await tester.tap(find.byKey(const ValueKey('same_college_checkbox_1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('member_college_field_1')),
        'GEC Thrissur',
      );
      await tester.pumpAndSettle();

      // Change leader college — ONLY Member #2 (checked) updates!
      await tester.enterText(
        find.widgetWithText(TextFormField, 'College / Institution *').first,
        'Christ College',
      );
      await tester.pumpAndSettle();

      final m2Field = tester.widget<TextFormField>(
        find.byKey(const ValueKey('member_college_field_0')),
      );
      final m3Field = tester.widget<TextFormField>(
        find.byKey(const ValueKey('member_college_field_1')),
      );
      expect(m2Field.controller!.text, 'Christ College');
      expect(m2Field.enabled, isFalse);
      expect(m3Field.controller!.text, 'GEC Thrissur');
      expect(m3Field.enabled, isTrue);
    });
  });

  group('v1.0.10 Multiple UPI accounts, QR regeneration & confirmation safety', () {
    test('All 3 approved UPI accounts encode pa, pn, am, cu, tn correctly', () {
      expect(SpotRegistrationDraft.approvedUpiAccounts.length, 3);
      final ev = EventModel.fromMap({
        'id': 'ev-quiz',
        'event_code': 'SRI27-QUIZ',
        'name': 'Inquizitive',
        'registration_type': 'both',
        'min_team_size': 1,
        'max_team_size': 2,
        'registration_fee': 100,
      });

      final defDraft = SpotRegistrationDraft(
        fullName: 'Alice',
        phone: '9876543210',
        email: 'a@x.com',
        college: 'STC',
        selectedEvent: ev,
      );
      expect(defDraft.selectedUpiAccount.upiId, 'abhiramcs2007@okicici');
      expect(defDraft.selectedUpiAccount.payeeName, 'Abhiram C S');

      for (final acc in SpotRegistrationDraft.approvedUpiAccounts) {
        final d = defDraft.copyWith(selectedUpiId: acc.upiId);
        final uri = Uri.parse(d.upiPaymentUrl);
        expect(uri.queryParameters['pa'], acc.upiId);
        expect(uri.queryParameters['pn'], acc.payeeName);
        expect(uri.queryParameters['am'], '100.00');
        expect(uri.queryParameters['cu'], 'INR');
        expect(uri.queryParameters['tn'], 'Inquizitive Registration');
      }
    });

    testWidgets('Switching UPI account regenerates QR and invalidates prior verification', (tester) async {
      tester.view.physicalSize = const Size(800, 2200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ev = EventModel.fromMap({
        'id': 'ev-quiz',
        'event_code': 'SRI27-QUIZ',
        'name': 'Inquizitive',
        'registration_type': 'both',
        'min_team_size': 1,
        'max_team_size': 2,
        'registration_fee': 100,
      });
      final draft = SpotRegistrationDraft(
        fullName: 'Alice',
        phone: '9876543210',
        email: 'a@x.com',
        college: 'STC',
        selectedEvent: ev,
        isPaymentVerified: true,
        transactionRef: 'OLD-REF-123',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: SpotPaymentScreen(
            volunteer: volunteer,
            draft: draft,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially verified with Abhiram default
      expect(find.text('Confirm Registration'), findsOneWidget);
      expect(find.textContaining('abhiramcs2007@okicici'), findsWidgets);

      // Switch to Nived K P — must invalidate verification and regenerate QR!
      await tester.tap(find.byKey(const ValueKey('upi_account_nivedpavery@oksbi')));
      await tester.pumpAndSettle();

      expect(find.text('Verify Payment to Continue'), findsOneWidget);
      expect(find.text('Paying to: Nived K P (nivedpavery@oksbi)'), findsOneWidget);
    });

    test('SpotRegistrationService sends selected upi_id, rejects undersized teams and blank member college', () async {
      final service = _FakeSpotService();
      final codex = EventModel.fromMap({
        'id': 'ev-relay',
        'event_code': 'SRI27-RELAY',
        'name': 'CODEX',
        'registration_type': 'team',
        'min_team_size': 2,
        'max_team_size': 2,
        'registration_fee': 150,
      });

      // Undersized (1 instead of 2) rejected
      final undersized = await service.createSpotRegistration(
        draft: SpotRegistrationDraft(
          fullName: 'Lead',
          phone: '9876543210',
          email: 'l@x.com',
          college: 'STC',
          selectedEvent: codex,
          isPaymentVerified: true,
          transactionRef: 'REF-1',
        ),
        volunteerId: volunteer.id,
      );
      expect(undersized.isSuccess, isFalse);

      // Blank member college rejected
      final blankCollege = await service.createSpotRegistration(
        draft: SpotRegistrationDraft(
          fullName: 'Lead',
          phone: '9876543210',
          email: 'l@x.com',
          college: 'STC',
          selectedEvent: codex,
          teamMembers: const [TeamMemberModel(name: 'M2', phone: '9876543211', college: '   ')],
          isPaymentVerified: true,
          transactionRef: 'REF-1',
        ),
        volunteerId: volunteer.id,
      );
      expect(blankCollege.isSuccess, isFalse);

      // Valid mixed-college submission sends payment.upi_id and actual member college
      final ok = await service.createSpotRegistration(
        draft: SpotRegistrationDraft(
          fullName: 'Lead',
          phone: '9876543210',
          email: 'l@x.com',
          college: 'STC',
          selectedEvent: codex,
          teamMembers: const [TeamMemberModel(name: 'M2', phone: '9876543211', college: 'GEC Thrissur')],
          isPaymentVerified: true,
          transactionRef: 'REF-OK-99',
          selectedUpiId: 'alansaj003@okicici',
        ),
        volunteerId: volunteer.id,
      );
      expect(ok.isSuccess, isTrue);
      final pay = service.lastPayload!['payment'] as Map<String, dynamic>;
      final members = service.lastPayload!['team_members'] as List;
      expect(pay['upi_id'], 'alansaj003@okicici');
      expect(pay['reference'], 'REF-OK-99');
      expect(members[0]['college'], 'GEC Thrissur');
      expect((members[0] as Map).containsKey('same_college_as_leader'), isFalse);
    });
  });
}

