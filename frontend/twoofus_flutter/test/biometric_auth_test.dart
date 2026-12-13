import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:twoofus_flutter/screens/login_screen.dart';
import 'package:twoofus_flutter/screens/security_screen.dart';
import 'package:twoofus_flutter/services/api_service.dart';
import 'package:twoofus_flutter/services/biometric_auth_service.dart';
import 'package:twoofus_flutter/theme/app_theme.dart';
import 'package:twoofus_flutter/theme/theme_controller.dart';
import 'package:twoofus_flutter/utils/session.dart';

/// Test-only fake hardware driver purely to exercise Dart/UI flows.
/// Does NOT substitute for physical Android StrongBox/TEE or iOS Secure Enclave
/// hardware verification.
class _FakeBiometricCryptoDriver implements BiometricCryptoDriver {
  BiometricCapabilities capabilities = const BiometricCapabilities(
    supported: true,
    status: 'available',
    supportsStrongBox: true,
    supportsAttestation: true,
    platform: 'android',
  );

  final Map<String, String> _keys = {};
  final Set<String> _invalidatedAliases = {};
  PlatformException? nextGenerateError;
  PlatformException? nextSignError;
  int signCallCount = 0;

  void invalidateAlias(String alias) => _invalidatedAliases.add(alias);
  bool hasAliasInKeystore(String alias) => _keys.containsKey(alias);

  @override
  Future<BiometricCapabilities> getCapabilities() async => capabilities;

  @override
  Future<String> getKeyStatus(String alias) async {
    if (_invalidatedAliases.contains(alias)) return 'invalidated';
    return _keys.containsKey(alias) ? 'valid' : 'missing';
  }

  @override
  Future<void> deleteKey(String alias) async {
    _keys.remove(alias);
    _invalidatedAliases.remove(alias);
  }

  @override
  Future<NativeEnrollmentResult> generateAndSignEnrollmentKey({
    required String alias,
    required String attestationChallengeB64,
    required String challengePayload,
    required String title,
    required String subtitle,
  }) async {
    if (nextGenerateError != null) {
      throw nextGenerateError!;
    }
    _keys[alias] = 'mock_hw_key_$alias';
    _invalidatedAliases.remove(alias);
    return NativeEnrollmentResult(
      publicKeySpki: base64Encode(utf8.encode('mock-spki-$alias')),
      signature: base64Encode(utf8.encode('mock-sig-$alias-$challengePayload')),
      attestationChain: const ['synthetic-leaf', 'synthetic-root'],
    );
  }

  @override
  Future<String> signChallenge({
    required String alias,
    required String challengePayload,
    required String title,
    required String subtitle,
  }) async {
    if (nextSignError != null) {
      throw nextSignError!;
    }
    if (_invalidatedAliases.contains(alias)) {
      throw PlatformException(
        code: 'KEY_INVALIDATED',
        message: 'Biometrics changed on this device.',
      );
    }
    if (!_keys.containsKey(alias)) {
      throw PlatformException(code: 'KEY_NOT_FOUND', message: 'Key missing');
    }
    signCallCount++;
    return base64Encode(utf8.encode('mock-sig-$alias-$challengePayload'));
  }
}

String _makeJwt({required int expEpochSeconds, int sub = 101}) {
  final header = base64Url.encode(utf8.encode(jsonEncode({'alg': 'HS256', 'typ': 'JWT'})));
  final payload = base64Url.encode(
    utf8.encode(jsonEncode({'sub': '$sub', 'exp': expEpochSeconds, 'amr': ['pwd']})),
  );
  return '$header.$payload.fakesig';
}

void main() {
  final Map<String, String?> secureStore = {};
  late _FakeBiometricCryptoDriver fakeDriver;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map<dynamic, dynamic>?;
      final key = args?['key']?.toString();
      switch (call.method) {
        case 'read':
          return key != null ? secureStore[key] : null;
        case 'write':
          if (key != null) secureStore[key] = args?['value']?.toString();
          return null;
        case 'delete':
          if (key != null) secureStore.remove(key);
          return null;
        case 'deleteAll':
          secureStore.clear();
          return null;
        default:
          return null;
      }
    });
  });

  setUp(() {
    secureStore.clear();
    SharedPreferences.setMockInitialValues({});
    fakeDriver = _FakeBiometricCryptoDriver();
    BiometricAuthService.driver = fakeDriver;
    ApiService.testHttpClient = null;
  });

  tearDown(() {
    ApiService.testHttpClient = null;
    BiometricAuthService.driver = const MethodChannelBiometricCryptoDriver();
  });

  group('Session & JWT expiration isolation', () {
    test('isTokenExpired detects expired and malformed JWTs cleanly', () {
      final now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final expiredJwt = _makeJwt(
        expEpochSeconds: now.subtract(const Duration(seconds: 10)).millisecondsSinceEpoch ~/ 1000,
      );
      final validJwt = _makeJwt(
        expEpochSeconds: now.add(const Duration(minutes: 15)).millisecondsSinceEpoch ~/ 1000,
      );

      expect(Session.isTokenExpired(expiredJwt, now: now), isTrue);
      expect(Session.isTokenExpired('not-a-jwt', now: now), isTrue);
      expect(Session.isTokenExpired(validJwt, now: now), isFalse);
    });

    test('logout and JWT expiration clear session JWT while preserving biometric enrollment', () async {
      SharedPreferences.setMockInitialValues({
        'twoofus_bio_accounts_v1': jsonEncode([
          {
            'user_id': 7,
            'email': 'alice@twoofus.app',
            'username': 'alice',
            'credential_id': 'cred_alice_1',
            'device_name': 'Pixel 9',
            'enrolled_at': '2026-06-01T10:00:00Z',
          }
        ]),
      });
      await Session.saveLogin(
        token: _makeJwt(
          expEpochSeconds: DateTime.now().toUtc().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000,
          sub: 7,
        ),
        userId: 7,
        username: 'alice',
        email: 'alice@twoofus.app',
      );
      expect(await Session.hasValidSession(), isTrue);

      await Session.logout();
      expect(await Session.getToken(), isNull);
      expect(await Session.hasValidSession(), isFalse);
      final accountsAfterLogout = await BiometricAuthService.listEnrolledAccounts();
      expect(accountsAfterLogout.length, 1);
      expect(accountsAfterLogout.first.credentialId, 'cred_alice_1');

      // Expired JWT must be purged and never retained as biometric fallback
      final expired = _makeJwt(expEpochSeconds: 1000, sub: 7);
      await Session.saveLogin(token: expired, userId: 7, username: 'alice', email: 'alice@twoofus.app');
      expect(await Session.hasValidSession(), isFalse);
      expect(await Session.getToken(), isNull);
      expect((await BiometricAuthService.listEnrolledAccounts()).length, 1);
    });
  });

  group('BiometricAuthService (mocked native hardware + MockClient API)', () {
    test('enrollment rolls back native key if server /enroll/verify rejects attestation', () async {
      await Session.saveLogin(
        token: _makeJwt(expEpochSeconds: 9999999999, sub: 42),
        userId: 42,
        username: 'alice',
        email: 'alice@test.com',
      );

      ApiService.testHttpClient = MockClient((req) async {
        if (req.url.path.endsWith('/auth/biometric/enroll/challenge')) {
          return http.Response(
            jsonEncode({
              'challenge_id': 'ch_enroll_1',
              'credential_id': 'cred_new_42',
              'challenge_payload': 'twoofus:biometric-auth:v1|twoofus|enroll|ch_enroll_1|cred_new_42|42|abc|2099Z',
              'attestation_challenge_b64': base64Encode([1, 2, 3, 4]),
              'expires_in_seconds': 60,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({'detail': 'Hardware attestation chain invalid.'}),
          403,
        );
      });

      final res = await BiometricAuthService.enrollCurrentDevice(
        userId: 42,
        email: 'alice@test.com',
        username: 'alice',
      );
      expect(res.status, BiometricOutcomeStatus.failed);
      expect(fakeDriver.hasAliasInKeystore('twoofus_bio_cred_new_42'), isFalse);
      expect(await BiometricAuthService.getEnrolledAccountForUser(42), isNull);
    });

    test('multi-account isolation on shared device & selective forgetAccountOnDevice', () async {
      await Session.saveLogin(
        token: _makeJwt(expEpochSeconds: 9999999999, sub: 1),
        userId: 1,
        username: 'alice',
        email: 'alice@test.com',
      );

      int counter = 0;
      ApiService.testHttpClient = MockClient((req) async {
        if (req.url.path.endsWith('/auth/biometric/enroll/challenge')) {
          counter++;
          final cred = 'cred_user_$counter';
          return http.Response(
            jsonEncode({
              'challenge_id': 'ch_$counter',
              'credential_id': cred,
              'challenge_payload': 'payload_$counter',
              'attestation_challenge_b64': base64Encode([counter, 2, 3, 4]),
              'expires_in_seconds': 60,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'credential_id': 'cred_user_$counter',
            'device_name': 'Shared Phone',
            'platform': 'android',
            'is_active': true,
            'attestation_verified': true,
            'created_at': '2026-06-01T12:00:00Z',
          }),
          200,
        );
      });

      final resA = await BiometricAuthService.enrollCurrentDevice(
        userId: 1,
        email: 'alice@test.com',
        username: 'alice',
      );
      final resB = await BiometricAuthService.enrollCurrentDevice(
        userId: 2,
        email: 'bob@test.com',
        username: 'bob',
      );
      expect(resA.isSuccess, isTrue);
      expect(resB.isSuccess, isTrue);

      final all = await BiometricAuthService.listEnrolledAccounts();
      expect(all.length, 2);
      expect(fakeDriver.hasAliasInKeystore('twoofus_bio_cred_user_1'), isTrue);
      expect(fakeDriver.hasAliasInKeystore('twoofus_bio_cred_user_2'), isTrue);

      // Forget Alice only -> Bob's local credential & hardware key remain intact
      await BiometricAuthService.forgetAccountOnDevice(1);
      expect(fakeDriver.hasAliasInKeystore('twoofus_bio_cred_user_1'), isFalse);
      expect(fakeDriver.hasAliasInKeystore('twoofus_bio_cred_user_2'), isTrue);
      expect(await BiometricAuthService.getEnrolledAccountForUser(1), isNull);
      expect(await BiometricAuthService.getEnrolledAccountForUser(2), isNotNull);
    });

    test('handles cancellation, lockout, key invalidation, unsupported hardware, revoked credential & preserves enrollment on transient network failure', () async {
      await Session.saveLogin(
        token: _makeJwt(expEpochSeconds: 9999999999, sub: 55),
        userId: 55,
        username: 'carol',
        email: 'carol@test.com',
      );

      ApiService.testHttpClient = MockClient((req) async {
        if (req.url.path.endsWith('/auth/biometric/enroll/challenge')) {
          return http.Response(
            jsonEncode({
              'challenge_id': 'c_e55',
              'credential_id': 'cred_55',
              'challenge_payload': 'p_e55',
              'attestation_challenge_b64': base64Encode([5, 5]),
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/auth/biometric/enroll/verify')) {
          return http.Response(
            jsonEncode({'credential_id': 'cred_55', 'device_name': 'Pixel', 'platform': 'android', 'is_active': true, 'attestation_verified': true, 'created_at': '2026-06-01T12:00:00Z'}),
            200,
          );
        }
        return http.Response(
          jsonEncode({'challenge_id': 'c_a55', 'challenge_payload': 'p_a55', 'expires_in_seconds': 60}),
          200,
        );
      });

      final enrolled = await BiometricAuthService.enrollCurrentDevice(
        userId: 55,
        email: 'carol@test.com',
        username: 'carol',
      );
      final account = enrolled.enrolledAccount!;

      // Clear session token completely before biometric sign-in tests
      await Session.logout();
      expect(await Session.getToken(), isNull);

      // 1. Cancellation
      fakeDriver.nextSignError = PlatformException(code: 'BIOMETRIC_CANCELLED', message: 'Cancelled');
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.cancelled);
      expect(await BiometricAuthService.getEnrolledAccountForUser(55), isNotNull);

      // 2. Lockout
      fakeDriver.nextSignError = PlatformException(code: 'BIOMETRIC_LOCKOUT', message: 'Locked');
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.lockout);

      // 3. Transient network error preserves local credential
      fakeDriver.nextSignError = null;
      ApiService.testHttpClient = MockClient((req) async => throw Exception('No network'));
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.networkError);
      expect(await BiometricAuthService.getEnrolledAccountForUser(55), isNotNull);

      // 4. Server credential revocation
      ApiService.testHttpClient = MockClient((req) async {
        if (req.url.path.endsWith('/auth/biometric/challenge')) {
          return http.Response(jsonEncode({'challenge_id': 'c2', 'challenge_payload': 'p2', 'expires_in_seconds': 60}), 200);
        }
        return http.Response(jsonEncode({'detail': 'Biometric credential revoked.'}), 401);
      });
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.credentialRevoked);

      // 5. Mandatory 2FA continuation does not treat temp_token as access_token
      ApiService.testHttpClient = MockClient((req) async {
        if (req.url.path.endsWith('/auth/biometric/challenge')) {
          return http.Response(jsonEncode({'challenge_id': 'c3', 'challenge_payload': 'p3', 'expires_in_seconds': 60}), 200);
        }
        return http.Response(
          jsonEncode({'requires_2fa': true, 'two_factor_method': 'totp', 'temp_token': 'temp_jwt_only', 'user_id': 55}),
          200,
        );
      });
      final twoFaRes = await BiometricAuthService.signInWithAccount(account);
      expect(twoFaRes.status, BiometricOutcomeStatus.requires2fa);
      expect(await Session.getToken(), isNull);

      // 6. Key invalidated by OS biometric enrollment change
      fakeDriver.invalidateAlias(account.alias);
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.keyInvalidated);

      // 7. Unsupported hardware
      fakeDriver.capabilities = const BiometricCapabilities.unsupported();
      expect((await BiometricAuthService.signInWithAccount(account)).status, BiometricOutcomeStatus.unsupportedHardware);
    });
  });

  group('LoginScreen & SecurityScreen Widget Tests', () {
    testWidgets('LoginScreen hides active biometric button when no credential is enrolled', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
          home: const LoginScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Sign in with Biometrics'), findsNothing);
      expect(find.text('Continue with Google'), findsOneWidget);
    });

    testWidgets('LoginScreen shows enrolled account picker and forget option when multiple accounts enrolled', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await Session.saveLogin(token: _makeJwt(expEpochSeconds: 9999999999, sub: 1), userId: 1, username: 'alice', email: 'alice@test.com');
      int seq = 0;
      ApiService.testHttpClient = MockClient((req) async {
        seq++;
        return http.Response(
          req.url.path.endsWith('/enroll/challenge')
              ? jsonEncode({'challenge_id': 'c$seq', 'credential_id': 'cred_$seq', 'challenge_payload': 'p$seq', 'attestation_challenge_b64': base64Encode([1, 2])})
              : jsonEncode({'credential_id': 'cred_$seq', 'device_name': 'Phone', 'platform': 'android', 'is_active': true, 'attestation_verified': true, 'created_at': '2026-06-01T12:00:00Z'}),
          200,
        );
      });
      await BiometricAuthService.enrollCurrentDevice(userId: 1, email: 'alice@test.com', username: 'alice');
      await BiometricAuthService.enrollCurrentDevice(userId: 2, email: 'bob@test.com', username: 'bob');
      await Session.logout();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
          home: const LoginScreen(),
        ),
      );
      await tester.pumpAndSettle();

      final bioBtn = find.text('Sign in with Biometrics (2 accounts)');
      expect(bioBtn, findsOneWidget);
      await tester.ensureVisible(bioBtn);
      await tester.tap(bioBtn);
      await tester.pumpAndSettle();

      expect(find.text('Choose Biometric Account'), findsOneWidget);
      expect(find.text('alice@test.com'), findsOneWidget);
      expect(find.text('bob@test.com'), findsOneWidget);
    });

    testWidgets('SecurityScreen renders Biometric Sign-In credential details and revoke controls across dynamic theme', (tester) async {
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({
        'twoofus_bio_accounts_v1': jsonEncode([
          {
            'user_id': 10,
            'email': 'alice@test.com',
            'username': 'alice',
            'credential_id': 'cred_local_10',
            'device_name': 'Pixel 9 Pro',
            'enrolled_at': '2026-06-01T10:00:00Z',
          }
        ]),
      });
      await Session.saveLogin(
        token: _makeJwt(expEpochSeconds: 9999999999, sub: 10),
        userId: 10,
        username: 'alice',
        email: 'alice@test.com',
      );

      final localAuthChannel = MethodChannel('plugins.flutter.io/local_auth');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(localAuthChannel, (call) async => false);
      const MethodChannel('plugins.flutter.io/local_auth_android');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/local_auth_android'),
              (call) async => false);

      final client = MockClient((req) async {
        if (req.url.path.endsWith('/2fa/status')) {
          return http.Response(
            jsonEncode({
              'is_2fa_enabled': false,
              'two_factor_method': 'totp',
              'remaining_backup_codes': 0,
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/auth/biometric/credentials')) {
          return http.Response(
            jsonEncode([
              {
                'credential_id': 'cred_local_10',
                'device_name': 'Pixel 9 Pro',
                'platform': 'android',
                'is_active': true,
                'attestation_status': 'verified_tee',
                'created_at': '2026-06-01T10:00:00Z',
                'last_used_at': '2026-06-02T08:30:00Z',
                'revoked_at': null,
              },
              {
                'credential_id': 'cred_other_11',
                'device_name': 'iPad Air',
                'platform': 'ios',
                'is_active': true,
                'attestation_status': 'unverified',
                'created_at': '2026-05-15T14:00:00Z',
                'last_used_at': null,
                'revoked_at': null,
              },
            ]),
            200,
          );
        }
        return http.Response('{}', 200);
      });
      ApiService.testHttpClient = client;

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
              home: const SecurityScreen(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump(const Duration(milliseconds: 500));
        },
        () => client,
      );

      // Separate local device lock remains distinct from server Biometric Sign-In
      expect(find.text('Biometric Unlock'), findsOneWidget);
      expect(find.text('BIOMETRIC SIGN-IN'), findsOneWidget);
      expect(find.text('Pixel 9 Pro (This device)'), findsOneWidget);
      expect(find.text('iPad Air'), findsOneWidget);
      expect(find.text('Revoke'), findsNWidgets(2));
      expect(find.text('Revoke All Biometric Credentials'), findsOneWidget);
    });
  });
}
