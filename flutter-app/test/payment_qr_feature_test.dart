import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:srishti_volunteer/features/admin/screens/admin_dashboard_screen.dart';
import 'package:srishti_volunteer/features/auth/models/volunteer_model.dart';
import 'package:srishti_volunteer/features/dashboard/screens/dashboard_screen.dart';
import 'package:srishti_volunteer/features/event_staff/screens/event_staff_dashboard_screen.dart';
import 'package:srishti_volunteer/features/qr/screens/payment_qr_screen.dart';
import 'package:srishti_volunteer/features/registration/screens/registration_dashboard_screen.dart';

void main() {
  group('PaymentQrScreen & Role-Based Access Tests', () {
    testWidgets(
      '1. PaymentQrScreen renders exact QR asset and supports back navigation',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => PaymentQrScreen.open(context),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('Payment QR Code'), findsOneWidget);
        expect(find.text('OFFICIAL PAYMENT QR'), findsOneWidget);
        final img = tester.widget<Image>(find.byType(Image));
        expect(img.image, const AssetImage(PaymentQrScreen.qrAssetPath));

        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Open'), findsOneWidget);
      },
    );

    Future<void> verifyRoleCanOpenIdenticalQr(
      WidgetTester tester,
      Widget dashboard,
    ) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(MaterialApp(home: dashboard));
      await tester.pump(const Duration(milliseconds: 200));

      final qrButton = find.byIcon(Icons.qr_code_2_rounded);
      expect(qrButton, findsWidgets);
      await tester.tap(qrButton.first);
      await tester.pumpAndSettle();

      expect(find.text('Payment QR Code'), findsOneWidget);
      final img = tester.widget<Image>(find.byType(Image));
      expect(img.image, const AssetImage(PaymentQrScreen.qrAssetPath));

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Payment QR Code'), findsNothing);
    }

    testWidgets(
      '2. Registration role can open PaymentQrScreen and navigate back',
      (tester) async {
        const vol = VolunteerModel(
          id: 'v-reg',
          name: 'Registration Coord',
          username: 'srishti_registration',
          role: 'registration',
        );
        await verifyRoleCanOpenIdenticalQr(
          tester,
          const RegistrationDashboardScreen(volunteer: vol),
        );
      },
    );

    testWidgets(
      '3. Event Coordinator & Quiz Staff (event_staff) can open PaymentQrScreen',
      (tester) async {
        const vol = VolunteerModel(
          id: 'v-quiz',
          name: 'Quiz Coordinator',
          username: 'srishti_quiz',
          role: 'event_staff',
        );
        await verifyRoleCanOpenIdenticalQr(
          tester,
          const EventStaffDashboardScreen(volunteer: vol),
        );
      },
    );

    testWidgets('4. Administrator (admin) can open PaymentQrScreen', (
      tester,
    ) async {
      const vol = VolunteerModel(
        id: 'v-admin',
        name: 'Admin',
        username: 'srishti_admin',
        role: 'admin',
      );
      await verifyRoleCanOpenIdenticalQr(
        tester,
        const AdminDashboardScreen(volunteer: vol),
      );
    });

    testWidgets('5. General Volunteer (volunteer) can open PaymentQrScreen', (
      tester,
    ) async {
      const vol = VolunteerModel(
        id: 'v-gen',
        name: 'General Volunteer',
        username: 'gen_vol',
        role: 'volunteer',
      );
      await verifyRoleCanOpenIdenticalQr(
        tester,
        const DashboardScreen(volunteer: vol),
      );
    });
  });
}
