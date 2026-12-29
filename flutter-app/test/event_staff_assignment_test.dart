import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:srishti_volunteer/core/services/supabase_service.dart';
import 'package:srishti_volunteer/features/events/models/event_model.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('SupabaseService.resolveAssignedEvents', () {
    test('1. retrieves multiple assigned events from joined query', () async {
      final result = await SupabaseService.resolveAssignedEvents(
        volunteerId: 'vol-relay',
        fetchJoined: (id) async {
          expect(id, 'vol-relay');
          return [
            {
              'volunteer_id': 'vol-relay',
              'event_id': 'ev-relay',
              'events': {
                'id': 'ev-relay',
                'event_code': 'SRI27-RELAY',
                'name': 'RELAY CODING',
                'category': 'Coding',
                'date': '2027-01-08',
                'start_time': '10:00:00',
                'end_time': '12:00:00',
                'registration_type': 'team',
                'max_team_size': 2,
                'registration_fee': 0.0,
                'prize_pool': '5000',
              },
            },
            {
              'volunteer_id': 'vol-relay',
              'event_id': 'ev-code',
              'events': {
                'id': 'ev-code',
                'event_code': 'SRI27-CODE',
                'name': 'Codex',
                'category': 'Coding',
                'date': '2027-01-08',
                'start_time': '10:00:00',
                'end_time': '12:00:00',
                'registration_type': 'team',
                'max_team_size': 2,
                'registration_fee': 0.0,
                'prize_pool': '5000',
              },
            },
          ];
        },
        fetchAssignments: (_) async => [],
        fetchEventsByIds: (_) async => [],
        fetchEventsByCodes: (_) async => [],
      );

      expect(result, hasLength(2));
      final models = result.map(EventModel.fromMap).toList();
      expect(models[0].eventCode, 'SRI27-RELAY');
      expect(models[1].eventCode, 'SRI27-CODE');
    });

    test('2. returns empty list when volunteer genuinely has no assignments', () async {
      final result = await SupabaseService.resolveAssignedEvents(
        volunteerId: 'vol-unassigned',
        fetchJoined: (_) async => [],
        fetchAssignments: (_) async => [],
        fetchEventsByIds: (_) async => [],
        fetchEventsByCodes: (_) async => [],
      );

      expect(result, isEmpty);
    });

    test('3. filters out assignments belonging to other volunteers', () async {
      final result = await SupabaseService.resolveAssignedEvents(
        volunteerId: 'vol-quiz',
        fetchJoined: (_) async => [
          {
            'volunteer_id': 'vol-other',
            'event_id': 'ev-trace',
            'events': {
              'id': 'ev-trace',
              'event_code': 'SRI17-TRACE',
              'name': 'TRACEBOT',
            },
          },
          {
            'volunteer_id': 'vol-quiz',
            'event_id': 'ev-quiz',
            'events': {
              'id': 'ev-quiz',
              'event_code': 'SRI27-QUIZ',
              'name': 'Inquizitive',
            },
          },
        ],
        fetchAssignments: (_) async => [],
        fetchEventsByIds: (_) async => [],
        fetchEventsByCodes: (_) async => [],
      );

      expect(result, hasLength(1));
      expect(result.first['event_code'], 'SRI27-QUIZ');
    });

    test('4. surfaces permission error (42501) as EventAssignmentQueryException', () async {
      await expectLater(
        () => SupabaseService.resolveAssignedEvents(
          volunteerId: 'vol-relay',
          fetchJoined: (_) async {
            throw const PostgrestException(
              message: 'permission denied for table event_staff',
              code: '42501',
            );
          },
          fetchAssignments: (_) async => [],
          fetchEventsByIds: (_) async => [],
          fetchEventsByCodes: (_) async => [],
        ),
        throwsA(
          isA<EventAssignmentQueryException>()
              .having((e) => e.code, 'code', '42501'),
        ),
      );
    });

    test('4b. surfaces network errors as EventAssignmentQueryException', () async {
      await expectLater(
        () => SupabaseService.resolveAssignedEvents(
          volunteerId: 'vol-relay',
          fetchJoined: (_) async => throw const SocketException('Offline'),
          fetchAssignments: (_) async => throw const SocketException('Offline'),
          fetchEventsByIds: (_) async => [],
          fetchEventsByCodes: (_) async => [],
        ),
        throwsA(
          isA<EventAssignmentQueryException>()
              .having((e) => e.code, 'code', 'NETWORK_ERROR'),
        ),
      );
    });

    test('5. handles missing or invalid event relationships safely', () async {
      final result = await SupabaseService.resolveAssignedEvents(
        volunteerId: 'vol-relay',
        fetchJoined: (_) async => [
          {
            'volunteer_id': 'vol-relay',
            'event_id': 'ev-broken-null',
            'events': null,
          },
          {
            'volunteer_id': 'vol-relay',
            'event_id': 'ev-broken-type',
            'events': 'invalid',
          },
          {
            'volunteer_id': 'vol-relay',
            'event_id': 'ev-valid',
            'events': {
              'id': 'ev-valid',
              'event_code': 'SRI27-RELAY',
              'name': 'RELAY CODING',
            },
          },
        ],
        fetchAssignments: (_) async => [],
        fetchEventsByIds: (_) async => [],
        fetchEventsByCodes: (_) async => [],
      );

      expect(result, hasLength(1));
      expect(result.first['id'], 'ev-valid');
    });

    test('6. falls back to two-step lookup by id and event_code when join returns null events', () async {
      final result = await SupabaseService.resolveAssignedEvents(
        volunteerId: 'vol-trace',
        fetchJoined: (_) async => [
          {
            'volunteer_id': 'vol-trace',
            'event_id': 'SRI17-TRACE',
            'events': null,
          },
        ],
        fetchAssignments: (_) async => [
          {'volunteer_id': 'vol-trace', 'event_id': 'SRI17-TRACE'},
        ],
        fetchEventsByIds: (_) async => [],
        fetchEventsByCodes: (codes) async {
          expect(codes, ['SRI17-TRACE']);
          return [
            {
              'id': '4c5a9331-2a31-445e-8a86-7108d1bd4777',
              'event_code': 'SRI17-TRACE',
              'name': 'TRACEBOT',
              'category': 'Robotics',
              'registration_type': 'team',
              'max_team_size': 4,
              'registration_fee': 300.0,
              'prize_pool': '15000',
            },
          ];
        },
      );

      expect(result, hasLength(1));
      final model = EventModel.fromMap(result.first);
      expect(model.name, 'TRACEBOT');
      expect(model.registrationFee, 250.0);
      expect(model.effectiveRegistrationFee, 250.0);
      expect(model.formattedPrizePool, '₹15000');
    });
  });
}
