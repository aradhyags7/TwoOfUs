import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_service.dart';

/// Platform channel abstraction so Flutter tests can mock native Keystore /
/// Secure Enclave calls while production runs directly against native hardware.
abstract class BiometricCryptoDriver {
  Future<BiometricCapabilities> getCapabilities();
  Future<String> getKeyStatus(String alias);
  Future<void> deleteKey(String alias);
  Future<NativeEnrollmentResult> generateAndSignEnrollmentKey({
    required String alias,
    required String attestationChallengeB64,
    required String challengePayload,
    required String title,
    required String subtitle,
  });
  Future<String> signChallenge({
    required String alias,
    required String challengePayload,
    required String title,
    required String subtitle,
  });
}

class MethodChannelBiometricCryptoDriver implements BiometricCryptoDriver {
  static const MethodChannel _channel = MethodChannel('com.twoofus/biometric_crypto');

  const MethodChannelBiometricCryptoDriver();

  @override
  Future<BiometricCapabilities> getCapabilities() async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      return const BiometricCapabilities(
        supported: false,
        status: 'unsupported',
        supportsStrongBox: false,
        supportsAttestation: false,
        platform: 'unsupported',
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getCapabilities');
      if (raw == null) {
        return const BiometricCapabilities.unsupported();
      }
      return BiometricCapabilities(
        supported: raw['supported'] == true,
        status: (raw['status'] ?? 'unsupported').toString(),
        supportsStrongBox: raw['supportsStrongBox'] == true,
        supportsAttestation: raw['supportsAttestation'] == true,
        platform: (raw['platform'] ?? (Platform.isIOS ? 'ios' : 'android')).toString(),
      );
    } on PlatformException {
      return const BiometricCapabilities.unsupported();
    } on MissingPluginException {
      return const BiometricCapabilities.unsupported();
    }
  }

  @override
  Future<String> getKeyStatus(String alias) async {
    try {
      final res = await _channel.invokeMethod<String>('getKeyStatus', {'alias': alias});
      return res ?? 'missing';
    } on MissingPluginException {
      return 'missing';
    } on PlatformException {
      return 'missing';
    }
  }

  @override
  Future<void> deleteKey(String alias) async {
    try {
      await _channel.invokeMethod<bool>('deleteKey', {'alias': alias});
    } catch (_) {}
  }

  @override
  Future<NativeEnrollmentResult> generateAndSignEnrollmentKey({
    required String alias,
    required String attestationChallengeB64,
    required String challengePayload,
    required String title,
    required String subtitle,
  }) async {
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'generateAndSignEnrollmentKey',
      {
        'alias': alias,
        'attestationChallengeB64': attestationChallengeB64,
        'challengePayload': challengePayload,
        'title': title,
        'subtitle': subtitle,
      },
    );
    if (raw == null) {
      throw PlatformException(
        code: 'KEY_GENERATION_FAILED',
        message: 'Native hardware key generation returned empty data.',
      );
    }
    final chainRaw = raw['attestationChain'];
    final chain = chainRaw is List
        ? chainRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    return NativeEnrollmentResult(
      publicKeySpki: (raw['publicKeySpki'] ?? '').toString(),
      signature: (raw['signature'] ?? '').toString(),
      attestationChain: chain,
    );
  }

  @override
  Future<String> signChallenge({
    required String alias,
    required String challengePayload,
    required String title,
    required String subtitle,
  }) async {
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'signChallenge',
      {
        'alias': alias,
        'challengePayload': challengePayload,
        'title': title,
        'subtitle': subtitle,
      },
    );
    final sig = raw?['signature']?.toString() ?? '';
    if (sig.isEmpty) {
      throw PlatformException(
        code: 'SIGNING_FAILED',
        message: 'Hardware signature response was empty.',
      );
    }
    return sig;
  }
}

class BiometricCapabilities {
  final bool supported;
  final String status;
  final bool supportsStrongBox;
  final bool supportsAttestation;
  final String platform;

  const BiometricCapabilities({
    required this.supported,
    required this.status,
    required this.supportsStrongBox,
    required this.supportsAttestation,
    required this.platform,
  });

  const BiometricCapabilities.unsupported()
      : supported = false,
        status = 'unsupported',
        supportsStrongBox = false,
        supportsAttestation = false,
        platform = 'unsupported';
}

class NativeEnrollmentResult {
  final String publicKeySpki;
  final String signature;
  final List<String> attestationChain;

  const NativeEnrollmentResult({
    required this.publicKeySpki,
    required this.signature,
    required this.attestationChain,
  });
}

class LocalBiometricAccount {
  final int userId;
  final String email;
  final String username;
  final String credentialId;
  final String deviceName;
  final String enrolledAt;

  const LocalBiometricAccount({
    required this.userId,
    required this.email,
    required this.username,
    required this.credentialId,
    required this.deviceName,
    required this.enrolledAt,
  });

  String get alias => 'twoofus_bio_$credentialId';

  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'email': email,
        'username': username,
        'credential_id': credentialId,
        'device_name': deviceName,
        'enrolled_at': enrolledAt,
      };

  factory LocalBiometricAccount.fromJson(Map<String, dynamic> json) {
    return LocalBiometricAccount(
      userId: (json['user_id'] as num).toInt(),
      email: (json['email'] ?? '').toString(),
      username: (json['username'] ?? '').toString(),
      credentialId: (json['credential_id'] ?? '').toString(),
      deviceName: (json['device_name'] ?? 'This Device').toString(),
      enrolledAt: (json['enrolled_at'] ?? '').toString(),
    );
  }
}

enum BiometricOutcomeStatus {
  success,
  requires2fa,
  reauthRequired,
  cancelled,
  lockout,
  lockoutPermanent,
  keyInvalidated,
  credentialRevoked,
  unsupportedHardware,
  networkError,
  failed,
}

class BiometricActionResult {
  final BiometricOutcomeStatus status;
  final String? message;
  final Map<String, dynamic>? authData;
  final LocalBiometricAccount? enrolledAccount;

  const BiometricActionResult({
    required this.status,
    this.message,
    this.authData,
    this.enrolledAccount,
  });

  bool get isSuccess => status == BiometricOutcomeStatus.success;
}

/// Manages server-verified hardware-backed ECDSA P-256 biometric credentials.
///
/// Completely separate from [SecurityService], which only controls local
/// device app-unlock PIN/biometrics.
class BiometricAuthService {
  static const String _kAccountsPrefKey = 'twoofus_bio_accounts_v1';
  static const String _kInstallDeviceIdKey = 'twoofus_bio_install_device_id';

  static BiometricCryptoDriver driver = const MethodChannelBiometricCryptoDriver();

  static String aliasForCredential(String credentialId) => 'twoofus_bio_$credentialId';

  static Future<BiometricCapabilities> getCapabilities() => driver.getCapabilities();

  static Future<String> getOrCreateDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_kInstallDeviceIdKey);
    if (existing != null && existing.length >= 16) {
      return existing;
    }
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await prefs.setString(_kInstallDeviceIdKey, hex);
    return hex;
  }

  static String defaultDeviceName() {
    if (kIsWeb) return 'Web Browser';
    if (Platform.isAndroid) {
      final host = Platform.localHostname;
      if (host.isNotEmpty && host != 'localhost') {
        return 'Android ($host)';
      }
      return 'Android Device';
    }
    if (Platform.isIOS) {
      return 'iPhone / iPad';
    }
    return 'This Device';
  }

  static String currentPlatformName() {
    if (!kIsWeb && Platform.isIOS) return 'ios';
    return 'android';
  }

  static Future<List<LocalBiometricAccount>> listEnrolledAccounts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kAccountsPrefKey);
      if (raw == null || raw.isEmpty) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((m) => LocalBiometricAccount.fromJson(Map<String, dynamic>.from(m)))
          .where((acc) => acc.credentialId.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _saveAccounts(List<LocalBiometricAccount> accounts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kAccountsPrefKey,
      jsonEncode(accounts.map((a) => a.toJson()).toList()),
    );
  }

  static Future<LocalBiometricAccount?> getEnrolledAccountForUser(int userId) async {
    final accounts = await listEnrolledAccounts();
    for (final acc in accounts) {
      if (acc.userId == userId) return acc;
    }
    return null;
  }

  static Future<String> getLocalEnrollmentStatus(int userId) async {
    final acc = await getEnrolledAccountForUser(userId);
    if (acc == null) return 'not_enrolled';
    final status = await driver.getKeyStatus(acc.alias);
    return status; // valid | invalidated | missing | unsupported_software
  }

  static Future<void> forgetAccountOnDevice(int userId) async {
    final accounts = await listEnrolledAccounts();
    final target = accounts.where((a) => a.userId == userId).toList();
    for (final acc in target) {
      await driver.deleteKey(acc.alias);
    }
    final remaining = accounts.where((a) => a.userId != userId).toList();
    await _saveAccounts(remaining);
  }

  static Future<void> forgetCredentialOnDevice(String credentialId) async {
    await driver.deleteKey(aliasForCredential(credentialId));
    final accounts = await listEnrolledAccounts();
    final remaining = accounts.where((a) => a.credentialId != credentialId).toList();
    await _saveAccounts(remaining);
  }

  static Future<BiometricActionResult> enrollCurrentDevice({
    required int userId,
    required String email,
    required String username,
    String? reauthToken,
    String? customDeviceName,
  }) async {
    final caps = await getCapabilities();
    if (!caps.supported) {
      return BiometricActionResult(
        status: BiometricOutcomeStatus.unsupportedHardware,
        message: _capabilityMessage(caps.status),
      );
    }

    final deviceId = await getOrCreateDeviceId();
    final deviceName = (customDeviceName != null && customDeviceName.trim().isNotEmpty)
        ? customDeviceName.trim()
        : defaultDeviceName();

    final challengeRes = await ApiService.biometricEnrollChallenge(
      deviceId: deviceId,
      deviceName: deviceName,
      platform: caps.platform.isNotEmpty ? caps.platform : currentPlatformName(),
      reauthToken: reauthToken,
    );

    if (challengeRes == null) {
      return const BiometricActionResult(
        status: BiometricOutcomeStatus.networkError,
        message: 'Unable to reach TwoOfUs server. Please check your connection.',
      );
    }
    if (challengeRes['status_code'] == 403 &&
        challengeRes['error_code'] == 'reauth_required') {
      return BiometricActionResult(
        status: BiometricOutcomeStatus.reauthRequired,
        message: challengeRes['error']?.toString() ??
            'Please confirm your password or Google sign-in to enroll biometrics.',
      );
    }
    if (challengeRes.containsKey('error')) {
      final isNet = challengeRes['network_error'] == true;
      return BiometricActionResult(
        status: isNet ? BiometricOutcomeStatus.networkError : BiometricOutcomeStatus.failed,
        message: challengeRes['error'].toString(),
      );
    }

    final challengeId = challengeRes['challenge_id'].toString();
    final credentialId = challengeRes['credential_id'].toString();
    final challengePayload = challengeRes['challenge_payload'].toString();
    final attestationChallengeB64 = challengeRes['attestation_challenge_b64'].toString();
    final alias = aliasForCredential(credentialId);

    NativeEnrollmentResult nativeRes;
    try {
      nativeRes = await driver.generateAndSignEnrollmentKey(
        alias: alias,
        attestationChallengeB64: attestationChallengeB64,
        challengePayload: challengePayload,
        title: 'Enable Biometric Sign-In',
        subtitle: 'Verify biometrics to bind hardware key for $username',
      );
    } on PlatformException catch (e) {
      await driver.deleteKey(alias);
      return _mapPlatformException(e);
    }

    final verifyRes = await ApiService.biometricEnrollVerify(
      challengeId: challengeId,
      credentialId: credentialId,
      publicKeySpki: nativeRes.publicKeySpki,
      signature: nativeRes.signature,
      attestationChain: nativeRes.attestationChain,
      reauthToken: reauthToken,
    );

    if (verifyRes == null || verifyRes.containsKey('error')) {
      // Enrollment proof-of-possession did not activate on server -> remove local unverified key.
      await driver.deleteKey(alias);
      final isNet = verifyRes == null || verifyRes['network_error'] == true;
      return BiometricActionResult(
        status: isNet ? BiometricOutcomeStatus.networkError : BiometricOutcomeStatus.failed,
        message: verifyRes?['error']?.toString() ?? 'Failed to verify biometric enrollment.',
      );
    }

    // Delete any superseded native key for this same userId before persisting the new credential.
    final existingAccounts = await listEnrolledAccounts();
    for (final old in existingAccounts) {
      if (old.userId == userId && old.credentialId != credentialId) {
        await driver.deleteKey(old.alias);
      }
    }

    final accountRecord = LocalBiometricAccount(
      userId: userId,
      email: email,
      username: username,
      credentialId: credentialId,
      deviceName: (verifyRes['device_name'] ?? deviceName).toString(),
      enrolledAt: (verifyRes['created_at'] ?? DateTime.now().toUtc().toIso8601String()).toString(),
    );
    final updated = existingAccounts.where((a) => a.userId != userId).toList()
      ..add(accountRecord);
    await _saveAccounts(updated);

    return BiometricActionResult(
      status: BiometricOutcomeStatus.success,
      enrolledAccount: accountRecord,
    );
  }

  static Future<BiometricActionResult> signInWithAccount(
    LocalBiometricAccount account,
  ) async {
    final caps = await getCapabilities();
    if (!caps.supported) {
      return BiometricActionResult(
        status: BiometricOutcomeStatus.unsupportedHardware,
        message: _capabilityMessage(caps.status),
      );
    }

    final keyStatus = await driver.getKeyStatus(account.alias);
    if (keyStatus == 'invalidated') {
      return const BiometricActionResult(
        status: BiometricOutcomeStatus.keyInvalidated,
        message:
            'Your device biometrics changed since enrollment. Sign in with password or Google and re-enroll this device.',
      );
    }
    if (keyStatus != 'valid') {
      return const BiometricActionResult(
        status: BiometricOutcomeStatus.keyInvalidated,
        message:
            'No valid hardware key was found on this device. Please sign in with password or Google.',
      );
    }

    final challengeRes = await ApiService.biometricChallenge(
      credentialId: account.credentialId,
      userId: account.userId,
    );
    if (challengeRes == null) {
      return const BiometricActionResult(
        status: BiometricOutcomeStatus.networkError,
        message: 'Cannot reach server. Check your connection and try again.',
      );
    }
    if (challengeRes['network_error'] == true) {
      // Never delete local enrollment on transient network failure.
      return BiometricActionResult(
        status: BiometricOutcomeStatus.networkError,
        message: challengeRes['error']?.toString() ?? 'Connection error.',
      );
    }
    if (challengeRes.containsKey('error')) {
      final statusCode = challengeRes['status_code'];
      if (statusCode == 404 || (statusCode is int && statusCode >= 500)) {
        return const BiometricActionResult(
          status: BiometricOutcomeStatus.networkError,
          message: 'Biometric sign-in is unavailable on the server. Use your password or Google.',
        );
      }
      if (statusCode != 401) {
        return BiometricActionResult(
          status: BiometricOutcomeStatus.failed,
          message: challengeRes['error'].toString(),
        );
      }
      return BiometricActionResult(
        status: BiometricOutcomeStatus.credentialRevoked,
        message: challengeRes['error']?.toString() ??
            'Biometric sign-in unavailable for this device. Sign in with password or Google.',
      );
    }

    final challengeId = challengeRes['challenge_id'].toString();
    final challengePayload = challengeRes['challenge_payload'].toString();

    String signature;
    try {
      signature = await driver.signChallenge(
        alias: account.alias,
        challengePayload: challengePayload,
        title: 'Sign In to TwoOfUs',
        subtitle: 'Confirm biometrics for ${account.email.isNotEmpty ? account.email : account.username}',
      );
    } on PlatformException catch (e) {
      return _mapPlatformException(e);
    }

    final verifyRes = await ApiService.biometricVerify(
      challengeId: challengeId,
      credentialId: account.credentialId,
      userId: account.userId,
      signature: signature,
    );
    if (verifyRes == null || verifyRes['network_error'] == true) {
      // Never erase local credential metadata on transient network failure.
      return BiometricActionResult(
        status: BiometricOutcomeStatus.networkError,
        message: verifyRes?['error']?.toString() ?? 'Cannot reach server to complete sign-in.',
      );
    }
    if (verifyRes.containsKey('error')) {
      final errMsg = verifyRes['error'].toString();
      if (verifyRes['status_code'] == 401 &&
          errMsg.toLowerCase().contains('revoked')) {
        return BiometricActionResult(
          status: BiometricOutcomeStatus.credentialRevoked,
          message: errMsg,
        );
      }
      return BiometricActionResult(
        status: BiometricOutcomeStatus.failed,
        message: errMsg,
      );
    }

    if (verifyRes['requires_2fa'] == true) {
      return BiometricActionResult(
        status: BiometricOutcomeStatus.requires2fa,
        authData: verifyRes,
      );
    }
    if (verifyRes.containsKey('access_token')) {
      return BiometricActionResult(
        status: BiometricOutcomeStatus.success,
        authData: verifyRes,
      );
    }

    return const BiometricActionResult(
      status: BiometricOutcomeStatus.failed,
      message: 'Unexpected response from biometric sign-in.',
    );
  }

  static BiometricActionResult _mapPlatformException(PlatformException e) {
    switch (e.code) {
      case 'BIOMETRIC_CANCELLED':
        return BiometricActionResult(
          status: BiometricOutcomeStatus.cancelled,
          message: e.message ?? 'Biometric verification was cancelled.',
        );
      case 'BIOMETRIC_LOCKOUT':
        return BiometricActionResult(
          status: BiometricOutcomeStatus.lockout,
          message: e.message ?? 'Too many attempts. Biometrics temporarily locked.',
        );
      case 'BIOMETRIC_LOCKOUT_PERMANENT':
        return BiometricActionResult(
          status: BiometricOutcomeStatus.lockoutPermanent,
          message: e.message ??
              'Biometrics locked. Unlock your device or sign in with password / Google.',
        );
      case 'KEY_INVALIDATED':
      case 'KEY_NOT_FOUND':
        return BiometricActionResult(
          status: BiometricOutcomeStatus.keyInvalidated,
          message: e.message ??
              'Biometrics changed on this device. Please sign in with password and re-enroll.',
        );
      case 'UNSUPPORTED_HARDWARE':
      case 'HARDWARE_BACKED_REQUIRED':
      case 'NO_BIOMETRICS_ENROLLED':
      case 'BIOMETRIC_UNAVAILABLE':
      case 'SECURITY_UPDATE_REQUIRED':
        return BiometricActionResult(
          status: BiometricOutcomeStatus.unsupportedHardware,
          message: e.message ?? 'Strong biometric hardware is unavailable.',
        );
      default:
        return BiometricActionResult(
          status: BiometricOutcomeStatus.failed,
          message: e.message ?? 'Biometric verification failed.',
        );
    }
  }

  static String _capabilityMessage(String status) {
    switch (status) {
      case 'none_enrolled':
        return 'No strong biometrics are enrolled in device settings.';
      case 'no_hardware':
        return 'This device lacks strong biometric hardware required for hardware-backed sign-in.';
      case 'hardware_unavailable':
        return 'Biometric sensor is temporarily unavailable.';
      case 'security_update_required':
        return 'A device security update is required before biometrics can be enabled.';
      default:
        return 'Hardware-backed biometric sign-in is not supported on this device.';
    }
  }
}
