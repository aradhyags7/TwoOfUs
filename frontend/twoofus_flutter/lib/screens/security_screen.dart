import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/api_service.dart';
import '../services/biometric_auth_service.dart';
import '../services/google_auth_service.dart';
import '../services/security_service.dart';
import '../theme/app_theme.dart';
import '../theme/theme_controller.dart';
import '../utils/app_feedback.dart';
import '../utils/session.dart';
import '../widgets/design_system/design_system.dart';
import '../widgets/passcode_lock_button.dart';
import 'passcode_setup_screen.dart';
import 'two_factor_setup_screen.dart';

// ─────────────────────────────────────────────────────────────────────────────
// TwoOfUs — Security & Cryptographic Protection Center
// ─────────────────────────────────────────────────────────────────────────────

class SecurityScreen extends StatefulWidget {
  const SecurityScreen({super.key});

  @override
  State<SecurityScreen> createState() => _SecurityScreenState();
}

class _SecurityScreenState extends State<SecurityScreen> {
  bool passcodeEnabled = false;
  bool fingerprintEnabled = false;
  bool biometricsSupported = false;
  bool is2faEnabled = false;
  String twoFactorMethod = "totp";
  int remainingBackupCodes = 0;
  String autoLockDuration = "immediately";
  Map<String, String> storageStatus = {
    "status": "Active",
    "detail": "Hardware KeyStore / Keychain active",
  };
  BiometricCapabilities serverBioCaps = const BiometricCapabilities.unsupported();
  LocalBiometricAccount? localBioAccount;
  String localBioKeyStatus = "not_enrolled";
  List<Map<String, dynamic>> serverBioCredentials = [];
  bool isBioBusy = false;
  bool isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadSecuritySettings();
  }

  Future<void> _loadSecuritySettings() async {
    await SecurityService.refreshPasscodeState();
    final hasCode = await SecurityService.hasPasscode();
    final fpEnabled = await SecurityService.isFingerprintEnabled();
    final bioSupport = await SecurityService.isBiometricSupported();
    final autoLock = await SecurityService.getAutoLock();
    final storageInfo = await SecurityService.getEncryptedStorageStatus();
    final bioCaps = await BiometricAuthService.getCapabilities();
    final currentUserId = await Session.getUserId();
    final localAcc = currentUserId != null
        ? await BiometricAuthService.getEnrolledAccountForUser(currentUserId)
        : null;
    final keyStatus = currentUserId != null
        ? await BiometricAuthService.getLocalEnrollmentStatus(currentUserId)
        : "not_enrolled";

    bool twoFa = false;
    String method = "totp";
    int backupCount = 0;
    List<Map<String, dynamic>> credentials = [];
    try {
      final twoFaStatus = await ApiService.get2FAStatus();
      if (twoFaStatus != null) {
        twoFa = twoFaStatus["is_2fa_enabled"] == true;
        method = twoFaStatus["two_factor_method"] ?? "totp";
        backupCount = (twoFaStatus["remaining_backup_codes"] ?? 0) as int;
      }
      final fetchedCreds = await ApiService.getBiometricCredentials();
      if (fetchedCreds != null) {
        credentials = fetchedCreds;
      }
    } catch (_) {}

    if (mounted) {
      setState(() {
        passcodeEnabled = hasCode;
        fingerprintEnabled = fpEnabled;
        biometricsSupported = bioSupport;
        is2faEnabled = twoFa;
        twoFactorMethod = method;
        remainingBackupCodes = backupCount;
        autoLockDuration = autoLock;
        storageStatus = storageInfo;
        serverBioCaps = bioCaps;
        localBioAccount = localAcc;
        localBioKeyStatus = keyStatus;
        serverBioCredentials = credentials;
        isLoading = false;
      });
    }
  }

  Future<String?> _promptReauthentication({required String actionLabel}) async {
    final passCtrl = TextEditingController();
    bool isSubmitting = false;
    String? errorMsg;

    return AppSheet.show<String>(
      context: context,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (ctx, setSheetState) => AppSheet(
          title: "Confirm Identity",
          subtitle: actionLabel,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (errorMsg != null) ...[
                Text(
                  errorMsg!,
                  style: TextStyle(
                    fontFamily: 'Inter',
                    color: ctx.appTheme.danger,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 10),
              ],
              AppTextField(
                controller: passCtrl,
                isPassword: true,
                label: "Account Password",
                hintText: "Enter your password",
                prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: AppButton(
                      text: "Cancel",
                      variant: AppButtonVariant.secondary,
                      onPressed: isSubmitting ? null : () => Navigator.pop(sheetCtx, null),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: AppButton(
                      text: "Verify Password",
                      isLoading: isSubmitting,
                      onPressed: isSubmitting
                          ? null
                          : () async {
                              final password = passCtrl.text;
                              if (password.isEmpty) return;
                              setSheetState(() {
                                isSubmitting = true;
                                errorMsg = null;
                              });
                              final res = await ApiService.reauthenticate(password: password);
                              if (!ctx.mounted) return;
                              if (res.containsKey('reauth_token')) {
                                Navigator.pop(sheetCtx, res['reauth_token'].toString());
                              } else {
                                setSheetState(() {
                                  isSubmitting = false;
                                  errorMsg = res['error']?.toString() ?? 'Verification failed.';
                                });
                              }
                            },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextButton.icon(
                onPressed: isSubmitting
                    ? null
                    : () async {
                        setSheetState(() {
                          isSubmitting = true;
                          errorMsg = null;
                        });
                        final idToken = await GoogleAuthService.obtainGoogleIdTokenForReauth();
                        if (idToken == null || idToken.isEmpty) {
                          if (!ctx.mounted) return;
                          setSheetState(() {
                            isSubmitting = false;
                            errorMsg = 'Google verification cancelled.';
                          });
                          return;
                        }
                        final res = await ApiService.reauthenticate(googleIdToken: idToken);
                        if (!ctx.mounted) return;
                        if (res.containsKey('reauth_token')) {
                          Navigator.pop(sheetCtx, res['reauth_token'].toString());
                        } else {
                          setSheetState(() {
                            isSubmitting = false;
                            errorMsg = res['error']?.toString() ?? 'Google reauth failed.';
                          });
                        }
                      },
                icon: const Icon(Icons.g_mobiledata_rounded, size: 22),
                label: const Text("Verify with Google Sign-In"),
              ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _onEnrollBiometricDevice({String? reauthToken}) async {
    if (isBioBusy) return;
    HapticFeedback.selectionClick();
    final userId = await Session.getUserId();
    final email = await Session.getEmail() ?? "";
    final username = await Session.getUsername() ?? "User";
    if (userId == null) return;

    setState(() => isBioBusy = true);
    try {
      final res = await BiometricAuthService.enrollCurrentDevice(
        userId: userId,
        email: email,
        username: username,
        reauthToken: reauthToken,
      );
      if (!mounted) return;

      if (res.status == BiometricOutcomeStatus.reauthRequired && reauthToken == null) {
        setState(() => isBioBusy = false);
        final token = await _promptReauthentication(
          actionLabel: "Verify identity to enroll hardware biometric sign-in",
        );
        if (token != null && mounted) {
          await _onEnrollBiometricDevice(reauthToken: token);
        }
        return;
      }

      if (res.isSuccess) {
        AppFeedback.showSuccess(
          context,
          "Hardware biometric sign-in enrolled on this device.",
        );
        await _loadSecuritySettings();
      } else if (res.status != BiometricOutcomeStatus.cancelled) {
        AppFeedback.showError(
          context,
          res.message ?? "Biometric enrollment failed.",
        );
      }
    } finally {
      if (mounted) setState(() => isBioBusy = false);
    }
  }

  Future<void> _onRevokeSingleCredential(
    Map<String, dynamic> cred, {
    String? reauthToken,
  }) async {
    final credId = (cred['credential_id'] ?? '').toString();
    if (credId.isEmpty) return;

    if (reauthToken == null) {
      final isCurrentDevice = localBioAccount?.credentialId == credId;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dlgCtx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('Revoke Biometric Device?'),
          content: Text(
            'Revoking "${cred['device_name'] ?? 'Device'}" disables biometric sign-in for it and immediately invalidates any active sessions issued by that device.${isCurrentDevice ? ' This device’s local hardware key will also be removed.' : ''}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dlgCtx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(dlgCtx, true),
              child: const Text('Revoke'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() => isBioBusy = true);
    try {
      final res = await ApiService.revokeBiometricCredential(
        credentialId: credId,
        reauthToken: reauthToken,
      );
      if (!mounted) return;

      if (res['error_code'] == 'reauth_required' && reauthToken == null) {
        setState(() => isBioBusy = false);
        final token = await _promptReauthentication(
          actionLabel: "Verify identity to revoke biometric device",
        );
        if (token != null && mounted) {
          await _onRevokeSingleCredential(cred, reauthToken: token);
        }
        return;
      }

      if (res['success'] == true) {
        if (localBioAccount?.credentialId == credId) {
          await BiometricAuthService.forgetCredentialOnDevice(credId);
        }
        if (!mounted) return;
        AppFeedback.showSuccess(
          context,
          "Biometric credential revoked and bound sessions ended.",
        );
        await _loadSecuritySettings();
      } else {
        AppFeedback.showError(
          context,
          res['error']?.toString() ?? 'Failed to revoke credential.',
        );
      }
    } finally {
      if (mounted) setState(() => isBioBusy = false);
    }
  }

  Future<void> _onRevokeAllCredentials({String? reauthToken}) async {
    if (reauthToken == null) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dlgCtx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: const Text('Revoke All Biometric Devices?'),
          content: const Text(
            'All biometric credentials across your devices will be permanently revoked, and any active sessions started with biometric sign-in will be immediately invalidated.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dlgCtx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(dlgCtx, true),
              child: const Text('Revoke All'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() => isBioBusy = true);
    try {
      final res = await ApiService.revokeAllBiometricCredentials(
        reauthToken: reauthToken,
      );
      if (!mounted) return;

      if (res['error_code'] == 'reauth_required' && reauthToken == null) {
        setState(() => isBioBusy = false);
        final token = await _promptReauthentication(
          actionLabel: "Verify identity to revoke all biometric devices",
        );
        if (token != null && mounted) {
          await _onRevokeAllCredentials(reauthToken: token);
        }
        return;
      }

      if (res['success'] == true) {
        final userId = await Session.getUserId();
        if (userId != null) {
          await BiometricAuthService.forgetAccountOnDevice(userId);
        }
        if (!mounted) return;
        AppFeedback.showSuccess(
          context,
          "All biometric credentials revoked (${res['revoked_count'] ?? 0} devices).",
        );
        await _loadSecuritySettings();
      } else {
        AppFeedback.showError(
          context,
          res['error']?.toString() ?? 'Failed to revoke all credentials.',
        );
      }
    } finally {
      if (mounted) setState(() => isBioBusy = false);
    }
  }

  String _formatIsoDate(dynamic raw) {
    if (raw == null) return 'Never';
    final str = raw.toString();
    if (str.isEmpty) return 'Never';
    try {
      final dt = DateTime.parse(str).toLocal();
      final m = dt.month.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      final hh = dt.hour.toString().padLeft(2, '0');
      final mm = dt.minute.toString().padLeft(2, '0');
      return '${dt.year}-$m-$d $hh:$mm';
    } catch (_) {
      return str;
    }
  }

  void _onTap2FATile() async {
    HapticFeedback.selectionClick();
    if (!is2faEnabled) {
      final res = await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const TwoFactorSetupScreen(),
        ),
      );
      if (res == true) _loadSecuritySettings();
    } else {
      _show2FAOptionsModal();
    }
  }

  void _show2FAOptionsModal() {
    final theme = context.appTheme;

    AppSheet.show(
      context: context,
      builder: (sheetCtx) => AppSheet(
        title: "Two-Factor Authentication",
        subtitle: "Active • ${twoFactorMethod == 'email' ? 'Email OTP' : 'Authenticator App'}",
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.success.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.success.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_rounded, color: theme.success, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      "$remainingBackupCodes recovery codes remaining. Keep them safe offline.",
                      style: TextStyle(
                        fontFamily: 'Inter',
                        color: theme.textPrimary,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            AppListTile(
              icon: Icons.refresh_rounded,
              title: "Reconfigure 2FA",
              subtitle: "Generate a new secret or switch method",
              onTap: () async {
                Navigator.pop(sheetCtx);
                final res = await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const TwoFactorSetupScreen(),
                  ),
                );
                if (res == true) _loadSecuritySettings();
              },
            ),
            Divider(height: 1, thickness: 1, color: theme.divider, indent: 56),
            AppListTile(
              icon: Icons.no_encryption_rounded,
              title: "Disable Two-Factor Auth",
              subtitle: "Requires account password verification",
              isDestructive: true,
              onTap: () {
                Navigator.pop(sheetCtx);
                _showDisable2FADialog();
              },
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  void _showDisable2FADialog() {
    final passCtrl = TextEditingController();
    bool isDisabling = false;

    AppSheet.show(
      context: context,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (context, setDlgState) => AppSheet(
          title: "Disable Two-Factor Auth",
          subtitle: "Confirm your account master password",
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppTextField(
                controller: passCtrl,
                isPassword: true,
                label: "Account Password",
                hintText: "Enter your password to verify",
                prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
                autofocus: true,
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: AppButton(
                      text: "Cancel",
                      variant: AppButtonVariant.secondary,
                      onPressed: () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: AppButton(
                      text: "Disable",
                      variant: AppButtonVariant.danger,
                      isLoading: isDisabling,
                      onPressed: isDisabling
                          ? null
                          : () async {
                              final pass = passCtrl.text.trim();
                              if (pass.isEmpty) return;
                              setDlgState(() => isDisabling = true);
                              final res = await ApiService.disable2FA(password: pass);
                              if (!mounted || !sheetCtx.mounted) return;
                              if (res != null && res["success"] == true) {
                                Navigator.pop(sheetCtx);
                                AppFeedback.showSuccess(context, "Two-Factor Authentication disabled");
                                _loadSecuritySettings();
                              } else {
                                setDlgState(() => isDisabling = false);
                                AppFeedback.showError(context, res?["error"] ?? "Invalid password.");
                              }
                            },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  void _onTapPasscodeTile() async {
    HapticFeedback.selectionClick();
    if (!passcodeEnabled) {
      final res = await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const PasscodeSetupScreen(mode: PasscodeMode.setup),
        ),
      );
      if (res == true) _loadSecuritySettings();
    } else {
      _showPasscodeOptions();
    }
  }

  void _showPasscodeOptions() {
    final theme = context.appTheme;

    AppSheet.show(
      context: context,
      builder: (sheetCtx) => AppSheet(
        title: "Local Passcode Options",
        subtitle: "Manage device PIN security",
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppListTile(
              icon: Icons.edit_rounded,
              title: "Change Passcode",
              subtitle: "Enter current PIN to set a new one",
              onTap: () async {
                Navigator.pop(sheetCtx);
                final res = await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const PasscodeSetupScreen(mode: PasscodeMode.change),
                  ),
                );
                if (res == true) _loadSecuritySettings();
              },
            ),
            Divider(height: 1, thickness: 1, color: theme.divider, indent: 56),
            AppListTile(
              icon: Icons.lock_open_rounded,
              title: "Turn Off Passcode",
              subtitle: "Remove local device PIN requirement",
              isDestructive: true,
              onTap: () async {
                Navigator.pop(sheetCtx);
                final res = await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const PasscodeSetupScreen(mode: PasscodeMode.disable),
                  ),
                );
                if (res == true) _loadSecuritySettings();
              },
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  void _onTapFingerprintTile() async {
    HapticFeedback.selectionClick();
    if (!passcodeEnabled) {
      AppFeedback.showInfo(
        context,
        "Please enable a local passcode first",
      );
      return;
    }

    if (!biometricsSupported) {
      AppFeedback.showInfo(
        context,
        "Biometric authentication is not supported on this device",
      );
      return;
    }

    if (fingerprintEnabled) {
      await SecurityService.disableFingerprint();
      _loadSecuritySettings();
    } else {
      final authenticated = await SecurityService.authenticateWithBiometrics(
        reason: "Authenticate to enable Biometric unlock",
      );
      if (authenticated) {
        await SecurityService.enableFingerprint(true);
        _loadSecuritySettings();
      } else {
        if (mounted) {
          AppFeedback.showError(
            context,
            "Biometric authentication failed",
          );
        }
      }
    }
  }

  void _onTapAutoLockTile() {
    HapticFeedback.selectionClick();
    final theme = context.appTheme;

    final options = [
      {"label": "Immediately", "val": "immediately"},
      {"label": "1 Minute", "val": "1 min"},
      {"label": "5 Minutes", "val": "5 mins"},
      {"label": "15 Minutes", "val": "15 mins"},
      {"label": "Never", "val": "never"},
    ];

    AppSheet.show(
      context: context,
      builder: (sheetCtx) => AppSheet(
        title: "Auto-Lock Duration",
        subtitle: "Lock the app when moved to background",
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ...options.map((opt) {
              final isSelected = autoLockDuration == opt["val"];
              return AppListTile(
                icon: Icons.timer_outlined,
                title: opt["label"]!,
                trailing: isSelected
                    ? Icon(Icons.check_circle_rounded, color: theme.isDark ? theme.accentBright : theme.accentFill)
                    : null,
                onTap: () async {
                  Navigator.pop(sheetCtx);
                  await SecurityService.setAutoLock(opt["val"]!);
                  _loadSecuritySettings();
                },
              );
            }),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  String _formatAutoLockDisplay(String val) {
    switch (val) {
      case "immediately":
        return "Immediately on background";
      case "1 min":
        return "After 1 minute";
      case "5 mins":
        return "After 5 minutes";
      case "15 mins":
        return "After 15 minutes";
      case "never":
        return "Never";
      default:
        return val;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppTheme>(
      valueListenable: ThemeController.currentTheme,
      builder: (context, activeTheme, _) {
        return Scaffold(
          backgroundColor: activeTheme.bg,
          appBar: AppBar(
            backgroundColor: activeTheme.bg,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: Text(
              "Security Center",
              style: TextStyle(
                fontFamily: 'Inter',
                color: activeTheme.textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 18,
                letterSpacing: -0.3,
              ),
            ),
            actions: const [
              PasscodeLockButton(),
              SizedBox(width: 12),
            ],
          ),
          body: isLoading
              ? Center(child: CircularProgressIndicator(color: activeTheme.accentFill))
              : ListView(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  children: [
                    // Section 1: Device Access Protection
                    SectionGroup(
                      title: "Device Lock",
                      footer: "Requires authentication whenever TwoOfUs is launched or resumed.",
                      children: [
                        AppListTile(
                          icon: Icons.lock_outline_rounded,
                          title: "Local Passcode",
                          subtitle: passcodeEnabled
                              ? "Enabled • 4-digit PIN lock"
                              : "Disabled • Require PIN on launch",
                          trailing: Switch(
                            activeThumbColor: activeTheme.accentFill,
                            value: passcodeEnabled,
                            onChanged: (_) => _onTapPasscodeTile(),
                          ),
                          onTap: _onTapPasscodeTile,
                        ),
                        AppListTile(
                          icon: Icons.fingerprint_rounded,
                          title: "Biometric Unlock",
                          subtitle: !biometricsSupported
                              ? "Hardware not detected"
                              : (fingerprintEnabled
                                  ? "Enabled • Face / Fingerprint active"
                                  : "Available • Fast authentication"),
                          trailing: Switch(
                            activeThumbColor: activeTheme.accentFill,
                            value: fingerprintEnabled,
                            onChanged: (_) => _onTapFingerprintTile(),
                          ),
                          onTap: _onTapFingerprintTile,
                        ),
                        AppListTile(
                          icon: Icons.timer_outlined,
                          title: "Auto-Lock",
                          subtitle: _formatAutoLockDisplay(autoLockDuration),
                          showChevron: true,
                          onTap: _onTapAutoLockTile,
                        ),
                      ],
                    ),

                    const SizedBox(height: 12),

                    // Section 2: Account Multi-Factor Authentication
                    SectionGroup(
                      title: "Account Authentication",
                      footer: "Adds a second layer of verification during sign-in on any new device.",
                      children: [
                        AppListTile(
                          icon: Icons.shield_outlined,
                          title: "Two-Factor Auth (2FA)",
                          subtitle: is2faEnabled
                              ? "Active • ${twoFactorMethod == 'email' ? 'Email OTP' : 'Authenticator App'}"
                              : "Disabled • Protect login with Authenticator or Email",
                          trailing: Switch(
                            activeThumbColor: activeTheme.accentFill,
                            value: is2faEnabled,
                            onChanged: (_) => _onTap2FATile(),
                          ),
                          onTap: _onTap2FATile,
                        ),
                      ],
                    ),

                    const SizedBox(height: 12),

                    // Section 2B: Account Biometric Sign-In (Hardware-Backed ECDSA P-256)
                    SectionGroup(
                      title: "Biometric Sign-In",
                      footer:
                          "Uses non-exportable device hardware keys separately from local app lock. Revoking a credential immediately ends biometric sessions issued by that device.",
                      children: [
                        AppListTile(
                          icon: Icons.fingerprint_rounded,
                          title: "This Device Key",
                          subtitle: !serverBioCaps.supported
                              ? "Hardware biometrics unavailable (${serverBioCaps.status})"
                              : (localBioKeyStatus == 'valid'
                                  ? "Enrolled • Hardware ECDSA P-256 active"
                                  : (localBioKeyStatus == 'invalidated'
                                      ? "Invalidated by OS biometric change • Re-enroll required"
                                      : "Not enrolled • Bind hardware key for sign-in")),
                          trailing: isBioBusy
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : TextButton(
                                  onPressed: !serverBioCaps.supported
                                      ? null
                                      : () => _onEnrollBiometricDevice(),
                                  child: Text(
                                    localBioKeyStatus == 'valid' ? "Re-enroll" : "Enroll",
                                    style: TextStyle(
                                      fontFamily: 'Inter',
                                      fontWeight: FontWeight.w600,
                                      color: serverBioCaps.supported
                                          ? activeTheme.accentFill
                                          : activeTheme.textSecondary,
                                    ),
                                  ),
                                ),
                          onTap: !serverBioCaps.supported || isBioBusy
                              ? null
                              : () => _onEnrollBiometricDevice(),
                        ),
                        for (final cred in serverBioCredentials)
                          AppListTile(
                            icon: cred['platform'] == 'ios'
                                ? Icons.phone_iphone_rounded
                                : Icons.smartphone_rounded,
                            title:
                                "${cred['device_name'] ?? 'Device'}${localBioAccount?.credentialId == cred['credential_id'] ? ' (This device)' : ''}",
                            subtitle:
                                "Status: ${cred['is_active'] == true ? 'Active' : 'Revoked'} • Enrolled: ${_formatIsoDate(cred['created_at'])}\nLast signed in: ${_formatIsoDate(cred['last_used_at'])}",
                            trailing: cred['is_active'] == true
                                ? TextButton(
                                    onPressed: isBioBusy
                                        ? null
                                        : () => _onRevokeSingleCredential(cred),
                                    child: Text(
                                      "Revoke",
                                      style: TextStyle(
                                        fontFamily: 'Inter',
                                        fontWeight: FontWeight.w600,
                                        color: activeTheme.danger,
                                      ),
                                    ),
                                  )
                                : Icon(
                                    Icons.block_rounded,
                                    size: 18,
                                    color: activeTheme.textSecondary,
                                  ),
                          ),
                        if (serverBioCredentials.any((c) => c['is_active'] == true))
                          AppListTile(
                            icon: Icons.delete_sweep_rounded,
                            title: "Revoke All Biometric Credentials",
                            subtitle: "Immediately blocks all devices & biometric sessions",
                            isDestructive: true,
                            onTap: isBioBusy ? null : () => _onRevokeAllCredentials(),
                          ),
                      ],
                    ),

                    const SizedBox(height: 12),

                    // Section 3: Encrypted Storage Architecture
                    SectionGroup(
                      title: "Cryptographic Storage",
                      footer: "Zero-knowledge encryption keys never leave this device unencrypted.",
                      children: [
                        AppListTile(
                          icon: Icons.verified_user_outlined,
                          title: "Hardware Keystore",
                          subtitle: "${storageStatus["status"]} • ${storageStatus["detail"]}",
                        ),
                        const AppListTile(
                          icon: Icons.key_rounded,
                          title: "Double Ratchet E2EE",
                          subtitle: "Curve25519 & XChaCha20-Poly1305 active",
                        ),
                      ],
                    ),

                    const SizedBox(height: 24),
                  ],
                ),
        );
      },
    );
  }
}