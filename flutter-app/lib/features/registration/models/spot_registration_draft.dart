import '../../events/models/event_model.dart';
import 'team_member_model.dart';

/// Approved UPI payment destination for Spot Registration.
class SpotUpiAccount {
  final String payeeName;
  final String upiId;

  const SpotUpiAccount({
    required this.payeeName,
    required this.upiId,
  });
}

/// Draft state holding form and payment progression during a spot registration flow.
class SpotRegistrationDraft {
  // Primary participant (Team Leader for team events)
  final String fullName;
  final String phone;
  final String email;
  final String college;
  final String yearOfStudy;

  // Selected event
  final EventModel? selectedEvent;

  // Team members (excluding leader)
  final List<TeamMemberModel> teamMembers;

  // Payment state
  final double amount;
  final bool isPaymentVerified;
  final String? transactionRef;
  final DateTime? verifiedAt;
  final String selectedUpiId;

  static const String officialUpiId = 'abhiramcs2007@okicici';
  static const String officialPayeeName = 'Abhiram C S';

  static const List<SpotUpiAccount> approvedUpiAccounts = [
    SpotUpiAccount(payeeName: 'Abhiram C S', upiId: 'abhiramcs2007@okicici'),
    SpotUpiAccount(payeeName: 'Nived K P', upiId: 'nivedpavery@oksbi'),
    SpotUpiAccount(payeeName: 'Alan Saj', upiId: 'alansaj003@okicici'),
  ];

  const SpotRegistrationDraft({
    this.fullName = '',
    this.phone = '',
    this.email = '',
    this.college = '',
    this.yearOfStudy = '1st Year',
    this.selectedEvent,
    this.teamMembers = const [],
    this.amount = 0.0,
    this.isPaymentVerified = false,
    this.transactionRef,
    this.verifiedAt,
    this.selectedUpiId = officialUpiId,
  });

  bool get isTeamRegistration =>
      (selectedEvent?.isTeamEvent ?? false) ||
      ((selectedEvent?.supportsTeam ?? false) && teamMembers.isNotEmpty);

  /// Total count of participants registered under this ticket: Leader (1) + Members.
  int get totalMembersCount => 1 + teamMembers.length;

  /// Resolves the currently selected approved UPI account (defaults to Abhiram C S).
  SpotUpiAccount get selectedUpiAccount {
    final normalized = selectedUpiId.trim().toLowerCase();
    for (final account in approvedUpiAccounts) {
      if (account.upiId == normalized) return account;
    }
    return approvedUpiAccounts.first;
  }

  /// Determines registration fee dynamically based on official app-side event
  /// pricing or event fee configuration.
  double get effectiveAmount {
    if (amount > 0) return amount;
    final eventFee = selectedEvent?.effectiveRegistrationFee;
    if (eventFee != null && eventFee > 0) {
      return eventFee;
    }
    return isTeamRegistration ? (100.0 * totalMembersCount) : 150.0;
  }

  /// UPI Deep-link / QR payload string for Indian UPI payment apps.
  String get upiPaymentUrl {
    final account = selectedUpiAccount;
    final amt = effectiveAmount.toStringAsFixed(2);
    final eventName = (selectedEvent?.name ?? 'Event').trim();
    final description = eventName.isNotEmpty
        ? '$eventName Registration'
        : 'SRISHTI Spot Registration';

    return Uri(
      scheme: 'upi',
      host: 'pay',
      queryParameters: {
        'pa': account.upiId,
        'pn': account.payeeName,
        'am': amt,
        'cu': 'INR',
        'tn': description,
      },
    ).toString();
  }

  SpotRegistrationDraft copyWith({
    String? fullName,
    String? phone,
    String? email,
    String? college,
    String? yearOfStudy,
    EventModel? selectedEvent,
    List<TeamMemberModel>? teamMembers,
    double? amount,
    bool? isPaymentVerified,
    String? transactionRef,
    bool clearTransactionRef = false,
    DateTime? verifiedAt,
    bool clearVerifiedAt = false,
    String? selectedUpiId,
  }) {
    return SpotRegistrationDraft(
      fullName: fullName ?? this.fullName,
      phone: phone ?? this.phone,
      email: email ?? this.email,
      college: college ?? this.college,
      yearOfStudy: yearOfStudy ?? this.yearOfStudy,
      selectedEvent: selectedEvent ?? this.selectedEvent,
      teamMembers: teamMembers ?? this.teamMembers,
      amount: amount ?? this.amount,
      isPaymentVerified: isPaymentVerified ?? this.isPaymentVerified,
      transactionRef: clearTransactionRef ? null : (transactionRef ?? this.transactionRef),
      verifiedAt: clearVerifiedAt ? null : (verifiedAt ?? this.verifiedAt),
      selectedUpiId: selectedUpiId ?? this.selectedUpiId,
    );
  }
}
