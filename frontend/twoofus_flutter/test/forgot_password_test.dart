import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:twoofus_flutter/screens/forgot_password_screen.dart';
import 'package:twoofus_flutter/theme/app_theme.dart';
import 'package:twoofus_flutter/theme/theme_controller.dart';

void main() {
  testWidgets(
    'ForgotPasswordScreen advances through OTP request and password reset on 200 responses',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
              home: const ForgotPasswordScreen(),
            ),
          );
          await tester.pumpAndSettle();

          // Step 1: Enter email and request verification code
          final emailField = find.byType(TextField).first;
          await tester.enterText(emailField, 'alice@example.com');
          await tester.tap(find.text('Send Verification Code'));
          await tester.pumpAndSettle();

          // Must advance to Step 2 with masked email and no credential error banner
          expect(find.text('Check Your Email'), findsOneWidget);
          expect(
            find.textContaining('al***@example.com'),
            findsWidgets,
          );
          expect(
            find.text('Failed to send reset code. Please check your credentials.'),
            findsNothing,
          );

          // Allow the Code Dispatched snackbar to auto-dismiss before tapping bottom button
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();

          // Step 2: Enter 6-digit OTP and new password
          final fields = find.byType(TextField);
          await tester.enterText(fields.at(0), '123456');
          await tester.enterText(fields.at(1), 'NewPass123!');
          await tester.enterText(fields.at(2), 'NewPass123!');
          await tester.ensureVisible(find.text('Set New Password'));
          await tester.tap(find.text('Set New Password'));
          await tester.pumpAndSettle();

          // Must advance to Step 3 completion screen
          expect(find.text('Password Reset Complete!'), findsOneWidget);
        },
        () => MockClient((request) async {
          if (request.url.path == '/forgot-password') {
            // Simulate legacy backend response without an explicit "success" key
            return http.Response(
              jsonEncode({
                'message': 'Reset code sent to your registered email',
                'email': 'alice@example.com',
                'username': 'alice',
                'expires_in_minutes': 15,
              }),
              200,
            );
          }
          if (request.url.path == '/reset-password') {
            return http.Response(
              jsonEncode({
                'message':
                    'Password reset successfully! You can now log in with your new password.',
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'detail': 'Not found'}), 404);
        }),
      );
    },
  );

  testWidgets(
    'ForgotPasswordScreen renders cleanly at narrow width and 1.3x text scale',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.3),
            ),
            child: child!,
          ),
          home: const ForgotPasswordScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Reset Your Password'), findsOneWidget);
      expect(find.text('Send Verification Code'), findsOneWidget);
    },
  );
}
