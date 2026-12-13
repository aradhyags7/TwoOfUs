import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:twoofus_flutter/screens/login_verification_screen.dart';

void main() {
  testWidgets(
    'Verification fits a narrow phone and allows email resend after 60s',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final requests = <http.Request>[];
      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(
              home: LoginVerificationScreen(tempToken: 'challenge'),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(LoginBackground), findsOneWidget);
          expect(
            tester.getSize(find.byType(TextField)).width,
            greaterThan(220),
          );
          final email = find.text('Send code by email');
          await tester.ensureVisible(email);
          await tester.pumpAndSettle();
          await tester.tap(email);
          await tester.pumpAndSettle();
          expect(find.textContaining('Resend email code in'), findsOneWidget);
          expect(jsonDecode(requests.single.body)['temp_token'], 'challenge');
          await tester.pump(const Duration(seconds: 60));
          expect(email, findsOneWidget);
          await tester.enterText(find.byType(TextField), '123456');
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pumpAndSettle();
          expect(find.text('Invalid code'), findsOneWidget);
          expect(jsonDecode(requests.last.body)['code'], '123456');
        },
        () => MockClient((request) async {
          requests.add(request);
          if (request.url.path.endsWith('send-code')) {
            return http.Response('{"email":"a@example.com"}', 200);
          }
          return http.Response('{"detail":"Invalid code"}', 400);
        }),
      );
    },
  );
}
