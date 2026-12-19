import 'dart:convert';

import '../../../core/utils/time_formatter.dart';

/// Supported attendance export scopes.
enum AttendanceExportScope {
  arrivals,
  eventAttendance,
}

/// Supported export file formats.
enum AttendanceExportFormat {
  csv,
  xlsx,
}

/// A single deduplicated row for Registration / Admin Fest Gate Arrivals export.
class ArrivalExportRow {
  final String participantId;
  final String participantCode;
  final String participantName;
  final String email;
  final String phone;
  final String college;
  final String department;
  final String year;
  final String checkinStatus;
  final String arrivalTimestamp;
  final String checkinSource;
  final String registeredEvents;

  const ArrivalExportRow({
    required this.participantId,
    required this.participantCode,
    required this.participantName,
    required this.email,
    required this.phone,
    required this.college,
    required this.department,
    required this.year,
    required this.checkinStatus,
    required this.arrivalTimestamp,
    required this.checkinSource,
    required this.registeredEvents,
  });

  static const List<String> headers = [
    'Participant Code',
    'Participant Name',
    'Email',
    'Phone',
    'College',
    'Department',
    'Year',
    'Check-in Status',
    'Arrival Timestamp',
    'Check-in Source',
    'Registered Events',
  ];

  List<String> toCells() => [
        participantCode,
        participantName,
        email,
        phone,
        college,
        department,
        year,
        checkinStatus,
        arrivalTimestamp,
        checkinSource,
        registeredEvents,
      ];

  factory ArrivalExportRow.fromMap(Map<String, dynamic> map) {
    return ArrivalExportRow(
      participantId: map['participant_id']?.toString() ?? '',
      participantCode: map['participant_code']?.toString() ?? '',
      participantName: map['participant_name']?.toString() ?? '',
      email: map['email']?.toString() ?? '',
      phone: map['phone']?.toString() ?? '',
      college: map['college']?.toString() ?? '',
      department: map['department']?.toString() ?? '',
      year: map['year']?.toString() ?? '',
      checkinStatus: map['checkin_status']?.toString() ?? 'Checked In',
      arrivalTimestamp: _formatExportTimestamp(map['checked_in_at']),
      checkinSource: map['checkin_source']?.toString() ?? '',
      registeredEvents: map['registered_events']?.toString() ?? '',
    );
  }
}

/// A single deduplicated row for Event Coordinator / Admin Event Attendance export.
class EventAttendanceExportRow {
  final String participantId;
  final String eventId;
  final String participantCode;
  final String participantName;
  final String email;
  final String phone;
  final String college;
  final String department;
  final String year;
  final String eventCode;
  final String eventName;
  final String checkinStatus;
  final String checkinTimestamp;
  final String checkinSource;
  final String registrationType;
  final String teamMembers;

  const EventAttendanceExportRow({
    required this.participantId,
    required this.eventId,
    required this.participantCode,
    required this.participantName,
    required this.email,
    required this.phone,
    required this.college,
    required this.department,
    required this.year,
    required this.eventCode,
    required this.eventName,
    required this.checkinStatus,
    required this.checkinTimestamp,
    required this.checkinSource,
    required this.registrationType,
    required this.teamMembers,
  });

  static const List<String> headers = [
    'Participant Code',
    'Participant Name',
    'Email',
    'Phone',
    'College',
    'Department',
    'Year',
    'Event Code',
    'Event Name',
    'Check-in Status',
    'Check-in Timestamp',
    'Check-in Source',
    'Registration Type',
    'Team Members',
  ];

  List<String> toCells() => [
        participantCode,
        participantName,
        email,
        phone,
        college,
        department,
        year,
        eventCode,
        eventName,
        checkinStatus,
        checkinTimestamp,
        checkinSource,
        registrationType,
        teamMembers,
      ];

  factory EventAttendanceExportRow.fromMap(Map<String, dynamic> map) {
    return EventAttendanceExportRow(
      participantId: map['participant_id']?.toString() ?? '',
      eventId: map['event_id']?.toString() ?? '',
      participantCode: map['participant_code']?.toString() ?? '',
      participantName: map['participant_name']?.toString() ?? '',
      email: map['email']?.toString() ?? '',
      phone: map['phone']?.toString() ?? '',
      college: map['college']?.toString() ?? '',
      department: map['department']?.toString() ?? '',
      year: map['year']?.toString() ?? '',
      eventCode: map['event_code']?.toString() ?? '',
      eventName: map['event_name']?.toString() ?? '',
      checkinStatus: map['checkin_status']?.toString() ?? 'Checked In',
      checkinTimestamp: _formatExportTimestamp(map['checked_in_at']),
      checkinSource: map['checkin_source']?.toString() ?? '',
      registrationType: map['registration_type']?.toString() ?? 'individual',
      teamMembers: formatTeamMembers(map['team_members']),
    );
  }

  /// Formats `registrations.team_members` JSONB into a readable list of teammates.
  static String formatTeamMembers(dynamic raw) {
    if (raw == null) return '';
    dynamic decoded = raw;
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || trimmed == '[]') return '';
      try {
        decoded = jsonDecode(trimmed);
      } catch (_) {
        return trimmed;
      }
    }
    if (decoded is! List || decoded.isEmpty) return '';

    final parts = <String>[];
    for (final entry in decoded) {
      if (entry is Map) {
        final name = entry['name']?.toString().trim() ?? '';
        final phone = entry['phone']?.toString().trim() ?? '';
        final college = entry['college']?.toString().trim() ?? '';
        final roll = entry['roll']?.toString().trim() ?? '';
        if (name.isEmpty) continue;
        final meta = [
          if (phone.isNotEmpty) phone,
          if (college.isNotEmpty) college,
          if (roll.isNotEmpty) roll,
        ].join(' / ');
        parts.add(meta.isNotEmpty ? '$name ($meta)' : name);
      } else if (entry != null && entry.toString().trim().isNotEmpty) {
        parts.add(entry.toString().trim());
      }
    }
    return parts.join('; ');
  }
}

String _formatExportTimestamp(dynamic raw) {
  if (raw == null) return '';
  final dt = TimeFormatter.parseToLocal(raw);
  if (dt == null) return raw.toString();
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  final ss = dt.second.toString().padLeft(2, '0');
  return '$y-$m-$d $hh:$mm:$ss';
}
