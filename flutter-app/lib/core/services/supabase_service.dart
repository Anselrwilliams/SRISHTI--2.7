import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../constants/supabase_config.dart';

/// Exception thrown when querying assigned events fails due to permission,
/// network, or database errors (distinct from an actual empty assignment list).
class EventAssignmentQueryException implements Exception {
  final String message;
  final String? code;

  const EventAssignmentQueryException(this.message, {this.code});

  @override
  String toString() =>
      code != null ? 'EventAssignmentQueryException($code): $message' : 'EventAssignmentQueryException: $message';
}

class SupabaseService {
  SupabaseService._();

  static final SupabaseService instance = SupabaseService._();

  bool _isInitialized = false;

  bool get isInitialized => _isInitialized;

  Future<void> initialize() async {
    if (!SupabaseConfig.isConfigured) {
      throw StateError(
        'Supabase configuration is missing. Pass SUPABASE_URL and '
        'SUPABASE_PUBLISHABLE_KEY via --dart-define when launching the app.',
      );
    }

    await Supabase.initialize(
      url: SupabaseConfig.supabaseUrl,
      publishableKey: SupabaseConfig.supabasePublishableKey,
    );

    _isInitialized = true;
  }

  SupabaseClient get client {
    if (!_isInitialized) {
      throw StateError(
        'SupabaseService has not been initialized. Call initialize() first.',
      );
    }

    return Supabase.instance.client;
  }

  Session? get currentSession =>
      _isInitialized ? client.auth.currentSession : null;

  User? get currentUser =>
      _isInitialized ? client.auth.currentUser : null;

  String? get currentUserEmail => currentUser?.email;

  bool get isAuthenticated => currentSession != null;

  Stream<AuthState> get authStateChanges => client.auth.onAuthStateChange;

  Future<AuthResponse> signInWithPassword({
    required String email,
    required String password,
  }) async {
    return await client.auth.signInWithPassword(
      email: email.trim(),
      password: password,
    );
  }

  Future<Map<String, dynamic>> signInWithUsername({
    required String username,
    required String password,
  }) async {
    final cleanUsername = username.trim().toLowerCase();
    if (cleanUsername.isEmpty || password.isEmpty) {
      throw const AuthException('Username and password are required');
    }

    final FunctionResponse response;
    try {
      response = await client.functions.invoke(
        'coordinator-login',
        body: {
          'username': cleanUsername,
          'password': password,
        },
      );
    } on FunctionsHttpException catch (e) {
      final details = e.details;
      String? errorMsg;
      if (details is Map) {
        errorMsg = details['error']?.toString();
      } else if (details is String && details.isNotEmpty) {
        try {
          final decoded = jsonDecode(details);
          if (decoded is Map && decoded['error'] != null) {
            errorMsg = decoded['error'].toString();
          }
        } catch (_) {
          errorMsg = details;
        }
      }

      if (e.status == 400) {
        throw AuthException(errorMsg ?? 'Username and password are required');
      } else if (e.status == 401) {
        throw AuthException(errorMsg ?? 'Invalid username or password');
      } else if (e.status == 429) {
        throw AuthException(errorMsg ?? 'Too many failed login attempts. Please try again later.');
      } else if (e.status >= 500) {
        throw const AuthException('Login service unavailable');
      } else {
        throw AuthException(errorMsg ?? 'Invalid username or password');
      }
    } on FunctionsRelayException {
      throw const AuthException('Login service unavailable');
    } on FunctionsFetchException {
      throw const AuthException('Network connection error');
    } on SocketException {
      throw const AuthException('Network connection error');
    } on TimeoutException {
      throw const AuthException('Network connection error');
    } catch (e) {
      if (e is AuthException) rethrow;
      final errStr = e.toString().toLowerCase();
      if (errStr.contains('socket') ||
          errStr.contains('network') ||
          errStr.contains('connection') ||
          errStr.contains('host lookup') ||
          errStr.contains('failed host lookup') ||
          errStr.contains('clientexception')) {
        throw const AuthException('Network connection error');
      }
      throw const AuthException('Login service unavailable');
    }

    final data = response.data;

    if (data is! Map) {
      throw const AuthException('Login service unavailable');
    }

    if (data['success'] != true) {
      throw AuthException(
        data['error']?.toString() ?? 'Invalid username or password',
      );
    }

    final sessionData = data['session'];

    if (sessionData is! Map) {
      throw const AuthException('Login service unavailable');
    }

    final refreshToken = sessionData['refresh_token']?.toString();

    if (refreshToken == null || refreshToken.isEmpty) {
      throw const AuthException('Login service unavailable');
    }

    await client.auth.setSession(refreshToken);

    return Map<String, dynamic>.from(data);
  }

  Future<Map<String, dynamic>?> getCurrentVolunteerProfile() async {
    final user = currentUser;

    if (user == null) {
      return null;
    }

    final response = await client
        .from('volunteers')
        .select('id, name, username, role, status')
        .eq('auth_user_id', user.id)
        .maybeSingle();

    if (response == null) {
      return null;
    }

    return Map<String, dynamic>.from(response);
  }

  static const String _legacyEventSelectColumns =
      'id, event_code, name, category, date, start_time, end_time, '
      'venue, capacity, status, registration_type, max_team_size, '
      'registration_fee, is_spot_registration_enabled, prize_pool, '
      'banner_url, rules_image_url, rules_text';

  static const String _eventSelectColumns =
      '$_legacyEventSelectColumns, min_team_size, coordinators';

  bool _isMissingColumnError(Object error) {
    final msg = error.toString();
    return msg.contains('42703') ||
        msg.contains('min_team_size') ||
        msg.contains('coordinators');
  }

  /// Retrieves events assigned to [volunteerId] via `event_staff`.
  ///
  /// Returns an empty list only when the volunteer genuinely has zero
  /// assignments. Throws [EventAssignmentQueryException] on permission,
  /// network, or query errors instead of masking them as empty.
  Future<List<Map<String, dynamic>>> getAssignedEvents(
    String volunteerId,
  ) async {
    return resolveAssignedEvents(
      volunteerId: volunteerId,
      fetchJoined: (id) async {
        final res = await client
            .from('event_staff')
            .select('volunteer_id, event_id, events(*)')
            .eq('volunteer_id', id);
        return List<Map<String, dynamic>>.from(res as List);
      },
      fetchAssignments: (id) async {
        final res = await client
            .from('event_staff')
            .select('volunteer_id, event_id')
            .eq('volunteer_id', id);
        return List<Map<String, dynamic>>.from(res as List);
      },
      fetchEventsByIds: (eventIds) async {
        try {
          final res = await client
              .from('events')
              .select(_eventSelectColumns)
              .inFilter('id', eventIds);
          return List<Map<String, dynamic>>.from(res as List);
        } catch (e) {
          if (!_isMissingColumnError(e)) rethrow;
          final res = await client
              .from('events')
              .select(_legacyEventSelectColumns)
              .inFilter('id', eventIds);
          return List<Map<String, dynamic>>.from(res as List);
        }
      },
      fetchEventsByCodes: (eventCodes) async {
        try {
          final res = await client
              .from('events')
              .select(_eventSelectColumns)
              .inFilter('event_code', eventCodes);
          return List<Map<String, dynamic>>.from(res as List);
        } catch (e) {
          if (!_isMissingColumnError(e)) rethrow;
          final res = await client
              .from('events')
              .select(_legacyEventSelectColumns)
              .inFilter('event_code', eventCodes);
          return List<Map<String, dynamic>>.from(res as List);
        }
      },
    );
  }

  /// Pure/injectable implementation of [getAssignedEvents] for unit testing.
  @visibleForTesting
  static Future<List<Map<String, dynamic>>> resolveAssignedEvents({
    required String volunteerId,
    required Future<List<Map<String, dynamic>>> Function(String volunteerId)
        fetchJoined,
    required Future<List<Map<String, dynamic>>> Function(String volunteerId)
        fetchAssignments,
    required Future<List<Map<String, dynamic>>> Function(List<String> eventIds)
        fetchEventsByIds,
    required Future<List<Map<String, dynamic>>> Function(List<String> eventCodes)
        fetchEventsByCodes,
  }) async {
    final cleanVolunteerId = volunteerId.trim();
    if (cleanVolunteerId.isEmpty) {
      return [];
    }

    // 1. Attempt joined select
    try {
      final joined = await fetchJoined(cleanVolunteerId);
      final List<Map<String, dynamic>> results = [];

      for (final item in joined) {
        final rowVolunteerId = item['volunteer_id']?.toString();
        if (rowVolunteerId != null &&
            rowVolunteerId.isNotEmpty &&
            rowVolunteerId != cleanVolunteerId) {
          continue;
        }
        final rawEvent = item['events'];
        if (rawEvent is Map && rawEvent['id'] != null) {
          results.add(Map<String, dynamic>.from(rawEvent));
        }
      }

      if (joined.isEmpty) {
        return [];
      }
      if (results.isNotEmpty) {
        return results;
      }
    } on PostgrestException catch (e) {
      debugPrint(
        'SupabaseService.getAssignedEvents joined query failed: '
        'code=${e.code}, message=${e.message}',
      );
      if (e.code == '42501') {
        throw EventAssignmentQueryException(
          'Permission denied reading event assignments.',
          code: e.code,
        );
      }
    } catch (e) {
      debugPrint(
        'SupabaseService.getAssignedEvents joined query error: ${e.runtimeType}',
      );
    }

    // 2. Fallback to two-step select
    try {
      final assignments = await fetchAssignments(cleanVolunteerId);
      if (assignments.isEmpty) {
        return [];
      }

      final eventIds = assignments
          .where((a) {
            final rowVolunteerId = a['volunteer_id']?.toString();
            return rowVolunteerId == null ||
                rowVolunteerId.isEmpty ||
                rowVolunteerId == cleanVolunteerId;
          })
          .map((a) => a['event_id']?.toString().trim() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet()
          .toList();

      if (eventIds.isEmpty) {
        return [];
      }

      // Try by id first
      try {
        final eventsById = await fetchEventsByIds(eventIds);
        if (eventsById.isNotEmpty) {
          return eventsById;
        }
      } on PostgrestException catch (e) {
        debugPrint(
          'SupabaseService.getAssignedEvents events-by-id failed: '
          'code=${e.code}, message=${e.message}',
        );
        throw EventAssignmentQueryException(
          'Failed to load assigned event details.',
          code: e.code,
        );
      }

      // Try by event_code if ids were stored as event codes
      try {
        final eventsByCode = await fetchEventsByCodes(eventIds);
        if (eventsByCode.isNotEmpty) {
          return eventsByCode;
        }
      } on PostgrestException catch (e) {
        debugPrint(
          'SupabaseService.getAssignedEvents events-by-code failed: '
          'code=${e.code}, message=${e.message}',
        );
        throw EventAssignmentQueryException(
          'Failed to load assigned event details.',
          code: e.code,
        );
      }

      return [];
    } on EventAssignmentQueryException {
      rethrow;
    } on PostgrestException catch (e) {
      debugPrint(
        'SupabaseService.getAssignedEvents fallback query failed: '
        'code=${e.code}, message=${e.message}',
      );
      throw EventAssignmentQueryException(
        'Unable to load event assignments.',
        code: e.code,
      );
    } on SocketException {
      throw const EventAssignmentQueryException(
        'Network error while loading event assignments.',
        code: 'NETWORK_ERROR',
      );
    } on TimeoutException {
      throw const EventAssignmentQueryException(
        'Timed out while loading event assignments.',
        code: 'TIMEOUT',
      );
    } catch (e) {
      debugPrint(
        'SupabaseService.getAssignedEvents unexpected error: ${e.runtimeType}',
      );
      throw const EventAssignmentQueryException(
        'Unexpected error loading event assignments.',
      );
    }
  }

  Future<void> signOut() async {
    await client.auth.signOut();
  }
}
