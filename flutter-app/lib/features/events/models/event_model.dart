import '../../../core/utils/time_formatter.dart';

/// Model representing a SRISHTI competition or workshop event.
class EventModel {
  final String id;
  final String eventCode;
  final String name;
  final String category;
  final String? venue;
  final String? date;
  final String? time;
  final String? startTime;
  final String? endTime;
  final int? capacity;
  final int registrationCount;
  final int attendanceCount;
  final String status;
  final String registrationType;
  final int? minTeamSize;
  final int? maxTeamSize;
  final double? registrationFee;
  final bool isSpotRegistrationEnabled;
  final String prizePool;
  final String? coordinators;
  final String? bannerUrl;
  final String? rulesImageUrl;
  final String? rulesText;

  const EventModel({
    required this.id,
    required this.eventCode,
    required this.name,
    required this.category,
    this.venue,
    this.date,
    this.time,
    this.startTime,
    this.endTime,
    this.capacity,
    this.registrationCount = 0,
    this.attendanceCount = 0,
    this.status = 'Upcoming',
    this.registrationType = 'individual',
    this.minTeamSize,
    this.maxTeamSize,
    this.registrationFee,
    this.isSpotRegistrationEnabled = true,
    this.prizePool = 'Prize Pool Updating',
    this.coordinators,
    this.bannerUrl,
    this.rulesImageUrl,
    this.rulesText,
  });

  bool get isBothEvent => registrationType.trim().toLowerCase() == 'both';
  bool get isTeamEvent => registrationType.trim().toLowerCase() == 'team';
  bool get supportsTeam => isTeamEvent || isBothEvent || effectiveMaxTeamSize > 1;
  bool get isIndividualEvent => !supportsTeam;

  static int? officialMinTeamSizeForEvent({
    required String eventCode,
    required String eventName,
  }) {
    final code = eventCode.trim().toUpperCase();
    final name = eventName.trim().toLowerCase();
    if (code == 'SRI17-TRACE' || code == 'SRI27-TRACEBOT' || name.contains('tracebot')) {
      return 1;
    }
    if (code == 'SRI27-CODE' || name.contains('coderush') || name.contains('relay coding')) {
      return 2;
    }
    if (code == 'SRI27-HUNT' || name.contains('hiest') || name.contains('heist')) {
      return 5;
    }
    if (code == 'SRI27-QUIZ' || name.contains('inquizitive') || name.contains('inquizituve')) {
      return 1;
    }
    if (code == 'SRI27-RELAY' || name.contains('codex')) {
      return 2;
    }
    return null;
  }

  static int? officialMaxTeamSizeForEvent({
    required String eventCode,
    required String eventName,
  }) {
    final code = eventCode.trim().toUpperCase();
    final name = eventName.trim().toLowerCase();
    if (code == 'SRI17-TRACE' || code == 'SRI27-TRACEBOT' || name.contains('tracebot')) {
      return 5;
    }
    if (code == 'SRI27-CODE' || name.contains('coderush') || name.contains('relay coding')) {
      return 2;
    }
    if (code == 'SRI27-HUNT' || name.contains('hiest') || name.contains('heist')) {
      return 5;
    }
    if (code == 'SRI27-QUIZ' || name.contains('inquizitive') || name.contains('inquizituve')) {
      return 2;
    }
    if (code == 'SRI27-RELAY' || name.contains('codex')) {
      return 2;
    }
    return null;
  }

  static String? officialCoordinatorsForEvent({
    required String eventCode,
    required String eventName,
  }) {
    final code = eventCode.trim().toUpperCase();
    final name = eventName.trim().toLowerCase();
    if (code == 'SRI17-TRACE' || code == 'SRI27-TRACEBOT' || name.contains('tracebot')) {
      return 'Abhiram & Akash';
    }
    if (code == 'SRI27-CODE' || name.contains('coderush') || name.contains('relay coding')) {
      return 'Anna & Meera';
    }
    if (code == 'SRI27-HUNT' || name.contains('hiest') || name.contains('heist')) {
      return 'Gift & Nandana';
    }
    if (code == 'SRI27-QUIZ' || name.contains('inquizitive') || name.contains('inquizituve')) {
      return 'Sreyesh & Vandana';
    }
    if (code == 'SRI27-RELAY' || name.contains('codex')) {
      return 'Haifa & Krishna';
    }
    return null;
  }

  int get effectiveMaxTeamSize {
    if (maxTeamSize != null && maxTeamSize! > 0) return maxTeamSize!;
    final official = officialMaxTeamSizeForEvent(eventCode: eventCode, eventName: name);
    if (official != null) return official;
    return (isTeamEvent || isBothEvent) ? 4 : 1;
  }

  int get effectiveMinTeamSize {
    final max = effectiveMaxTeamSize;
    int resolved;
    if (minTeamSize != null && minTeamSize! > 0) {
      resolved = minTeamSize!;
    } else {
      final official = officialMinTeamSizeForEvent(eventCode: eventCode, eventName: name);
      if (official != null) {
        resolved = official;
      } else {
        resolved = isTeamEvent ? 2 : 1;
      }
    }
    if (resolved > max) return max;
    return resolved < 1 ? 1 : resolved;
  }

  bool get isFixedTeamSize => effectiveMinTeamSize == effectiveMaxTeamSize && effectiveMaxTeamSize > 1;

  String get teamSizeLabel {
    final min = effectiveMinTeamSize;
    final max = effectiveMaxTeamSize;
    if (min == 1 && max == 1) return 'Individual (1)';
    if (min == max) return 'Exactly $min members';
    return '$min–$max members';
  }

  String? get effectiveCoordinators {
    final trimmed = coordinators?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    return officialCoordinatorsForEvent(eventCode: eventCode, eventName: name);
  }

  bool get isSystemEvent =>
      category.trim().toUpperCase() == 'SYSTEM' ||
      eventCode == 'COPPER_SYS_CONFIG' ||
      eventCode == 'CERT_TEMPLATE_CONFIG';

  bool get isCancelled => status.trim().toLowerCase() == 'cancelled';

  /// Official SRISHTI 2.7 application-side event registration prices (INR).
  static double? officialFeeForEvent({
    required String eventCode,
    required String eventName,
  }) {
    final code = eventCode.trim().toUpperCase();
    final name = eventName.trim().toLowerCase();

    // Authoritative production event-code mapping:
    // SRI27-CODE = CodeRush, SRI27-RELAY = Codex.
    if (code == 'SRI27-RELAY' || name.contains('codex')) {
      return 150.0;
    }
    if (code == 'SRI27-CODE' ||
        name.contains('coderush') ||
        name.contains('relay coding')) {
      return 150.0;
    }
    if (code == 'SRI27-QUIZ' ||
        name.contains('inquizituve') ||
        name.contains('inquizitive')) {
      return 100.0;
    }
    if (code == 'SRI27-HUNT' ||
        name.contains('hiest') ||
        name.contains('heist')) {
      return 250.0;
    }
    if (code == 'SRI17-TRACE' ||
        code == 'SRI27-TRACEBOT' ||
        name.contains('tracebot')) {
      return 250.0;
    }
    return null;
  }

  /// Authoritative application-side registration fee:
  /// prefers the official SRISHTI event price, otherwise falls back to the
  /// positive database `registrationFee`.
  double? get effectiveRegistrationFee {
    final official = officialFeeForEvent(eventCode: eventCode, eventName: name);
    if (official != null) return official;
    if (registrationFee != null && registrationFee! > 0) {
      return registrationFee;
    }
    return null;
  }

  String get formattedPrizePool {
    final trimmed = prizePool.trim();
    if (trimmed.isEmpty) return 'Prize Pool Updating';
    final numeric = double.tryParse(trimmed);
    if (numeric != null) {
      return '₹${numeric.toInt()}';
    }
    return trimmed;
  }

  factory EventModel.fromMap(Map<String, dynamic> map) {
    final rawStart = map['start_time']?.toString();
    final rawEnd = map['end_time']?.toString();
    final formattedStart = (rawStart != null && rawStart.trim().isNotEmpty)
        ? TimeFormatter.formatTime(rawStart)
        : null;
    final formattedEnd = (rawEnd != null && rawEnd.trim().isNotEmpty)
        ? TimeFormatter.formatTime(rawEnd)
        : null;

    final combinedTime = TimeFormatter.formatTimeRange(
      rawStart,
      rawEnd,
      fallback: map['time']?.toString() ?? '10:00 AM',
    );

    final rawRegType = map['registration_type']?.toString().toLowerCase() ??
        map['reg_type']?.toString().toLowerCase() ??
        'individual';

    final parsedMinTeam = int.tryParse(map['min_team_size']?.toString() ?? '');
    final parsedMaxTeam = int.tryParse(map['max_team_size']?.toString() ?? '') ??
        int.tryParse(map['team_size']?.toString() ?? '');

    final eventName = map['name']?.toString() ?? 'Event';
    final eventCode = map['event_code']?.toString() ?? '';
    final parsedCoordinators = map['coordinators']?.toString().trim();
    final effectiveMinTeam = parsedMinTeam ??
        officialMinTeamSizeForEvent(eventCode: eventCode, eventName: eventName);
    final effectiveMaxTeam = parsedMaxTeam ??
        officialMaxTeamSizeForEvent(eventCode: eventCode, eventName: eventName);
    final parsedFee = double.tryParse(map['registration_fee']?.toString() ?? '') ??
        double.tryParse(map['fee']?.toString() ?? '') ??
        double.tryParse(map['amount']?.toString() ?? '');
    final effectiveFee = officialFeeForEvent(
          eventCode: eventCode,
          eventName: eventName,
        ) ??
        parsedFee;

    return EventModel(
      id: map['id']?.toString() ?? '',
      eventCode: eventCode,
      name: eventName,
      category: map['category']?.toString() ?? 'General',
      venue: map['venue']?.toString() ?? 'Main Campus',
      date: map['date']?.toString() ?? map['event_date']?.toString() ?? '2027-01-08',
      time: combinedTime,
      startTime: formattedStart,
      endTime: formattedEnd,
      capacity: int.tryParse(map['capacity']?.toString() ?? ''),
      registrationCount: int.tryParse(map['registrations_count']?.toString() ?? '0') ?? 0,
      attendanceCount: int.tryParse(map['attendance_count']?.toString() ?? '0') ?? 0,
      status: map['status']?.toString() ?? 'Upcoming',
      registrationType: rawRegType,
      minTeamSize: effectiveMinTeam,
      maxTeamSize: effectiveMaxTeam,
      registrationFee: effectiveFee,
      isSpotRegistrationEnabled: map['is_spot_registration_enabled'] != false,
      prizePool: map['prize_pool']?.toString() ?? 'Prize Pool Updating',
      coordinators: (parsedCoordinators != null && parsedCoordinators.isNotEmpty)
          ? parsedCoordinators
          : officialCoordinatorsForEvent(eventCode: eventCode, eventName: eventName),
      bannerUrl: map['banner_url']?.toString(),
      rulesImageUrl: map['rules_image_url']?.toString(),
      rulesText: map['rules_text']?.toString(),
    );
  }

  EventModel copyWith({
    String? id,
    String? eventCode,
    String? name,
    String? category,
    String? venue,
    String? date,
    String? time,
    String? startTime,
    String? endTime,
    int? capacity,
    int? registrationCount,
    int? attendanceCount,
    String? status,
    String? registrationType,
    int? minTeamSize,
    int? maxTeamSize,
    double? registrationFee,
    bool? isSpotRegistrationEnabled,
    String? prizePool,
    String? coordinators,
    String? bannerUrl,
    String? rulesImageUrl,
    String? rulesText,
  }) {
    return EventModel(
      id: id ?? this.id,
      eventCode: eventCode ?? this.eventCode,
      name: name ?? this.name,
      category: category ?? this.category,
      venue: venue ?? this.venue,
      date: date ?? this.date,
      time: time ?? this.time,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      capacity: capacity ?? this.capacity,
      registrationCount: registrationCount ?? this.registrationCount,
      attendanceCount: attendanceCount ?? this.attendanceCount,
      status: status ?? this.status,
      registrationType: registrationType ?? this.registrationType,
      minTeamSize: minTeamSize ?? this.minTeamSize,
      maxTeamSize: maxTeamSize ?? this.maxTeamSize,
      registrationFee: registrationFee ?? this.registrationFee,
      isSpotRegistrationEnabled: isSpotRegistrationEnabled ?? this.isSpotRegistrationEnabled,
      prizePool: prizePool ?? this.prizePool,
      coordinators: coordinators ?? this.coordinators,
      bannerUrl: bannerUrl ?? this.bannerUrl,
      rulesImageUrl: rulesImageUrl ?? this.rulesImageUrl,
      rulesText: rulesText ?? this.rulesText,
    );
  }
}
