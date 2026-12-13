import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/api_service.dart';
import '../services/biometric_auth_service.dart';
import 'login_verification_screen.dart';
import '../services/google_auth_service.dart';
import '../theme/theme_controller.dart';
import '../utils/app_feedback.dart';
import '../utils/session.dart';
import '../widgets/design_system/design_system.dart';
import 'register_screen.dart';
import 'forgot_password_screen.dart';
import 'home_screen.dart';
import 'chat_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final emailController = TextEditingController();
  final passwordController = TextEditingController();

  bool isLoading = false;
  bool isGoogleLoading = false;
  bool isBiometricLoading = false;
  bool get _authBusy => isLoading || isGoogleLoading || isBiometricLoading;
  bool _isPasswordVisible = false;
  String? _errorMessage;

  List<LocalBiometricAccount> _enrolledAccounts = [];
  bool _hardwareBioSupported = false;
  bool _biometricsLoaded = false;

  @override
  void initState() {
    super.initState();
    emailController.addListener(_onTextChanged);
    passwordController.addListener(_onTextChanged);
    _loadBiometricState();
  }

  Future<void> _loadBiometricState() async {
    final caps = await BiometricAuthService.getCapabilities();
    final accounts = await BiometricAuthService.listEnrolledAccounts();
    final validAccounts = <LocalBiometricAccount>[];
    for (final acc in accounts) {
      final status = await BiometricAuthService.driver.getKeyStatus(acc.alias);
      if (status == 'valid') {
        validAccounts.add(acc);
      }
    }
    if (mounted) {
      setState(() {
        _hardwareBioSupported = caps.supported;
        _enrolledAccounts = validAccounts;
        _biometricsLoaded = true;
      });
    }
  }

  void _onTextChanged() {
    if (_errorMessage != null) {
      setState(() => _errorMessage = null);
    }
  }

  @override
  void dispose() {
    emailController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  Future<void> _handleSuccessfulAuth(
    Map<String, dynamic> authData, {
    bool viaBiometric = false,
  }) async {
    await Session.saveLogin(
      token: authData["access_token"],
      userId: authData["user_id"],
      username: authData["username"],
      email: authData["email"],
    );

    if (!viaBiometric && mounted) {
      await _maybeOfferBiometricEnrollment(authData);
    }


    if (!mounted) return;

    final pairStatus = await ApiService.getPairStatus(
      authData["user_id"],
      token: authData["access_token"],
    );

    if (!mounted) return;

    if (pairStatus != null &&
        pairStatus["connected"] == true &&
        pairStatus["partner_id"] != null) {
      final partnerId = pairStatus["partner_id"] as int;
      final partnerName = (pairStatus["partner_name"] ?? "Partner").toString();
      await Session.savePartner(partnerId, partnerName);

      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ChatScreen(
            partnerId: partnerId,
            partnerName: partnerName.isNotEmpty ? partnerName : "Partner",
          ),
        ),
      );
    } else {
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => const HomeScreen()),
      );
    }
  }

  Future<void> _maybeOfferBiometricEnrollment(
    Map<String, dynamic> authData,
  ) async {
    final userId = (authData['user_id'] as num?)?.toInt();
    if (userId == null) return;
    final caps = await BiometricAuthService.getCapabilities();
    if (!caps.supported) return;
    final status = await BiometricAuthService.getLocalEnrollmentStatus(userId);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('twoofus_bio_prompt_dismissed_$userId') == true) return;
    final credentials = await ApiService.getBiometricCredentials(token: authData['access_token']);
    if (credentials == null) return;
    if (status == 'valid') {
      final local = await BiometricAuthService.getEnrolledAccountForUser(userId);
      if (credentials.any((item) => item['credential_id'] == local?.credentialId && item['is_active'] == true)) return;
    }
    if (!mounted) return;

    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: true,
      builder: (dlgCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.fingerprint_rounded, color: Color(0xFF2B2723)),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Enable Biometric Sign-In?',
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: const Text(
          'Bind a hardware-backed biometric key on this device so you can sign back in after logout or session expiration without entering your password.',
          style: TextStyle(fontFamily: 'Inter', fontSize: 13.5, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgCtx, 'never'),
            child: const Text('Not Now'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dlgCtx, 'enable'),
            child: const Text('Enable'),
          ),
        ],
      ),
    );

    if (choice == 'never') {
      await prefs.setBool('twoofus_bio_prompt_dismissed_$userId', true);
      return;
    }
    if (choice != 'enable' || !mounted) return;

    final enrollRes = await BiometricAuthService.enrollCurrentDevice(
      userId: userId,
      email: (authData['email'] ?? '').toString(),
      username: (authData['username'] ?? 'User').toString(),
    );
    if (!mounted) return;
    if (enrollRes.isSuccess) {
      AppFeedback.showSuccess(
        context,
        'Hardware biometric sign-in enabled on this device.',
      );
    } else if (enrollRes.status != BiometricOutcomeStatus.cancelled) {
      AppFeedback.showInfo(
        context,
        enrollRes.message ?? 'Could not enable biometric sign-in right now.',
      );
    }
  }

  Future<void> _handleGoogleSignIn() async {
    if (_authBusy) return;
    HapticFeedback.lightImpact();
    setState(() {
      isGoogleLoading = true;
      _errorMessage = null;
    });

    try {
      final result = await GoogleAuthService.signInWithGoogle();
      if (!mounted) return;
      if (result == null) {
        // User cancelled
        return;
      }

      if (result.containsKey("requires_2fa") && result["requires_2fa"] == true) {
        await _verifyLogin(result["temp_token"]);
      } else if (result.containsKey("access_token")) {
        await _handleSuccessfulAuth(result);
      } else if (result.containsKey("error")) {
        setState(() => _errorMessage = result["error"].toString());
        AppFeedback.showError(context, result["error"].toString());
      } else {
        AppFeedback.showError(context, "Google Sign-In failed — please try again.");
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, "Google Sign-In error: $e");
      }
    } finally {
      if (mounted) setState(() => isGoogleLoading = false);
    }
  }

  Future<void> _verifyLogin(String tempToken, {bool viaBiometric = false}) async {
    FocusScope.of(context).unfocus();
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => LoginVerificationScreen(tempToken: tempToken),
      ),
    );
    if (mounted && result != null) {
      await _handleSuccessfulAuth(result, viaBiometric: viaBiometric);
    }
  }

  Future<void> login() async {
    if (_authBusy) return;
    HapticFeedback.lightImpact();
    setState(() => isLoading = true);
    try {
      final result = await ApiService.login(
        emailController.text.trim(),
        passwordController.text.trim(),
      );

      if (!mounted) return;

      if (result != null && result["requires_2fa"] == true) {
        final tempToken = result["temp_token"] as String;
        await _verifyLogin(tempToken);
      } else if (result != null && result.containsKey("access_token")) {
        await _handleSuccessfulAuth(result);
      } else {
        final errMsg = (result != null && result.containsKey("error"))
            ? result["error"].toString()
            : "Incorrect email or password";
        setState(() => _errorMessage = errMsg);
        AppFeedback.showError(
          context,
          errMsg,
          title: "Sign In Failed",
        );
      }
    } catch (_) {
      if (!mounted) return;
      const errMsg = "Cannot connect to server. Check your connection.";
      setState(() => _errorMessage = errMsg);
      AppFeedback.showError(
        context,
        errMsg,
        title: "Connection Error",
      );
    }
    if (mounted) setState(() => isLoading = false);
  }

  Future<void> _handleBiometricAuth() async {
    HapticFeedback.lightImpact();
    if (_authBusy) return;

    if (!_hardwareBioSupported) {
      if (!mounted) return;
      AppFeedback.showInfo(
        context,
        "Strong hardware biometrics are unavailable or not configured on this device. Use your password or Google Sign-In.",
      );
      return;
    }

    if (_enrolledAccounts.isEmpty) {
      if (!mounted) return;
      AppFeedback.showInfo(
        context,
        "No enrolled biometric account on this device. Sign in with your password or Google first.",
      );
      return;
    }

    LocalBiometricAccount? selected;
    if (_enrolledAccounts.length == 1) {
      selected = _enrolledAccounts.first;
    } else {
      selected = await _showAccountSelectorSheet();
    }
    if (selected == null || !mounted) return;

    await _signInWithSelectedBiometricAccount(selected);
  }

  Future<LocalBiometricAccount?> _showAccountSelectorSheet() async {
    final theme = context.appTheme;
    return AppSheet.show<LocalBiometricAccount>(
      context: context,
      builder: (sheetCtx) => AppSheet(
        title: "Choose Biometric Account",
        subtitle: "Each account uses an isolated hardware key on this device",
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final acc in _enrolledAccounts)
              AppListTile(
                icon: Icons.fingerprint_rounded,
                title: acc.username.isNotEmpty ? acc.username : acc.email,
                subtitle: acc.email,
                trailing: IconButton(
                  tooltip: 'Forget account on this device',
                  icon: Icon(Icons.delete_outline_rounded, color: theme.danger, size: 20),
                  onPressed: () async {
                    Navigator.pop(sheetCtx);
                    await _confirmForgetAccount(acc);
                  },
                ),
                onTap: () => Navigator.pop(sheetCtx, acc),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmForgetAccount(LocalBiometricAccount acc) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Text('Forget Account on This Device?'),
        content: Text(
          'Removes the local hardware biometric key for ${acc.email.isNotEmpty ? acc.email : acc.username} from this device. You can still sign in with password or Google.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgCtx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dlgCtx, true),
            child: const Text('Forget Account'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await BiometricAuthService.forgetAccountOnDevice(acc.userId);
    await _loadBiometricState();
    if (!mounted) return;
    AppFeedback.showInfo(context, 'Biometric credential removed from this device.');
  }

  Future<void> _signInWithSelectedBiometricAccount(LocalBiometricAccount account) async {
    setState(() {
      isBiometricLoading = true;
      _errorMessage = null;
    });

    try {
      final result = await BiometricAuthService.signInWithAccount(account);
      if (!mounted) return;

      switch (result.status) {
        case BiometricOutcomeStatus.success:
          await _handleSuccessfulAuth(result.authData!, viaBiometric: true);
          break;
        case BiometricOutcomeStatus.requires2fa:
          final tempToken = result.authData?['temp_token']?.toString() ?? '';
          if (tempToken.isEmpty) {
            AppFeedback.showError(context, 'Missing 2FA verification token.');
            return;
          }
          await _verifyLogin(tempToken, viaBiometric: true);
          break;
        case BiometricOutcomeStatus.cancelled:
          AppFeedback.showInfo(
            context,
            result.message ?? 'Biometric verification cancelled.',
          );
          break;
        case BiometricOutcomeStatus.lockout:
        case BiometricOutcomeStatus.lockoutPermanent:
        case BiometricOutcomeStatus.unsupportedHardware:
        case BiometricOutcomeStatus.failed:
          AppFeedback.showError(
            context,
            result.message ?? 'Biometric sign-in failed. Try password or Google Sign-In.',
          );
          break;
        case BiometricOutcomeStatus.networkError:
          // Keep local enrollment intact across transient connectivity errors.
          AppFeedback.showError(
            context,
            result.message ?? 'Network unavailable. Your biometric setup was preserved.',
          );
          break;
        case BiometricOutcomeStatus.keyInvalidated:
        case BiometricOutcomeStatus.credentialRevoked:
          setState(() => _errorMessage = result.message);
          AppFeedback.showError(
            context,
            result.message ?? 'Biometric credential is no longer valid.',
          );
          await _loadBiometricState();
          break;
        case BiometricOutcomeStatus.reauthRequired:
          AppFeedback.showError(context, result.message ?? 'Authentication required.');
          break;
      }
    } catch (_) {
      if (mounted) {
        AppFeedback.showError(context, 'Fingerprint sign-in could not finish. Try again or use your password.');
      }
    } finally {
      if (mounted) setState(() => isBiometricLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF7F2EB),
      body: Stack(
        children: [
          const Positioned.fill(child: LoginBackground()),

          // Main scrollable content
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 12),

                      // App Emblem & Branding
                      Center(
                        child: Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            color: const Color(0xFF191715),
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(
                              color: const Color(0x33D4AF37),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.18),
                                blurRadius: 18,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          alignment: Alignment.center,
                          child: CustomPaint(
                            size: const Size(38, 38),
                            painter: TwoOfUsLogoPainter(),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),

                      // Brand Title
                      const Text(
                        "TwoOfUs",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 26,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF1E1A17),
                          letterSpacing: -0.4,
                        ),
                      ),
                      const SizedBox(height: 4),

                      // Brand Subtitle
                      const Text(
                        "A private space for every connection.",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontFamily: 'Inter',
                          color: Color(0xFF756F67),
                          fontSize: 13,
                          letterSpacing: 0.1,
                        ),
                      ),
                      const SizedBox(height: 22),

                      // Floating Frosted Form Card
                      ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFAF7F2).withOpacity(0.92),
                              borderRadius: BorderRadius.circular(28),
                              border: Border.all(
                                color: Colors.white.withOpacity(0.85),
                                width: 1,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x14000000),
                                  blurRadius: 28,
                                  offset: Offset(0, 12),
                                ),
                              ],
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // Card Title
                                const Text(
                                  "Welcome back",
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFF1C1A17),
                                    letterSpacing: -0.3,
                                  ),
                                ),
                                const SizedBox(height: 4),

                                // Card Subtitle
                                const Text(
                                  "Continue your private conversations.",
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    color: Color(0xFF7D776F),
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 20),

                                // Error message callout
                                if (_errorMessage != null) ...[
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFBA3838).withOpacity(0.1),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                        color: const Color(0xFFBA3838).withOpacity(0.35),
                                        width: 1,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        const Icon(
                                          Icons.error_outline_rounded,
                                          color: Color(0xFFBA3838),
                                          size: 16,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            _errorMessage!,
                                            style: const TextStyle(
                                              fontFamily: 'Inter',
                                              color: Color(0xFFBA3838),
                                              fontSize: 13,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 14),
                                ],

                                // Email or Username Label
                                const Text(
                                  "Email or Username",
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF423D37),
                                  ),
                                ),
                                const SizedBox(height: 7),

                                // Email Input Pill
                                Container(
                                  height: 48,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF4EFE6),
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: const Color(0xFFE2DBD0),
                                      width: 1,
                                    ),
                                  ),
                                  child: TextField(
                                    controller: emailController,
                                    keyboardType: TextInputType.emailAddress,
                                    cursorColor: const Color(0xFFB88235),
                                    style: const TextStyle(
                                      fontFamily: 'Inter',
                                      fontSize: 14,
                                      color: Color(0xFF1E1A17),
                                    ),
                                    decoration: const InputDecoration(
                                      hintText: "Enter your email or username",
                                      hintStyle: TextStyle(
                                        fontFamily: 'Inter',
                                        fontSize: 13.5,
                                        color: Color(0xFFA39A8F),
                                      ),
                                      prefixIcon: Icon(
                                        Icons.mail_outline_rounded,
                                        size: 19,
                                        color: Color(0xFF8A8277),
                                      ),
                                      filled: true,
                                      fillColor: Colors.transparent,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      disabledBorder: InputBorder.none,
                                      errorBorder: InputBorder.none,
                                      contentPadding: EdgeInsets.symmetric(vertical: 14),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),

                                // Password Label
                                const Text(
                                  "Password",
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF423D37),
                                  ),
                                ),
                                const SizedBox(height: 7),

                                // Password Input Pill
                                Container(
                                  height: 48,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF4EFE6),
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: const Color(0xFFE2DBD0),
                                      width: 1,
                                    ),
                                  ),
                                  child: TextField(
                                    controller: passwordController,
                                    obscureText: !_isPasswordVisible,
                                    cursorColor: const Color(0xFFB88235),
                                    onSubmitted: (_) => login(),
                                    style: const TextStyle(
                                      fontFamily: 'Inter',
                                      fontSize: 14,
                                      color: Color(0xFF1E1A17),
                                    ),
                                    decoration: InputDecoration(
                                      hintText: "Enter your password",
                                      hintStyle: const TextStyle(
                                        fontFamily: 'Inter',
                                        fontSize: 13.5,
                                        color: Color(0xFFA39A8F),
                                      ),
                                      prefixIcon: const Icon(
                                        Icons.lock_outline_rounded,
                                        size: 19,
                                        color: Color(0xFF8A8277),
                                      ),
                                      suffixIcon: IconButton(
                                        icon: Icon(
                                          _isPasswordVisible
                                              ? Icons.visibility_outlined
                                              : Icons.visibility_off_outlined,
                                          size: 19,
                                          color: const Color(0xFF8A8277),
                                        ),
                                        onPressed: () {
                                          setState(() => _isPasswordVisible = !_isPasswordVisible);
                                        },
                                      ),
                                      filled: true,
                                      fillColor: Colors.transparent,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      disabledBorder: InputBorder.none,
                                      errorBorder: InputBorder.none,
                                      contentPadding: const EdgeInsets.symmetric(vertical: 14),
                                    ),
                                  ),
                                ),

                                // Forgot Password Link
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: TextButton(
                                    onPressed: () {
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => ForgotPasswordScreen(
                                            initialEmailOrUsername: emailController.text.trim(),
                                          ),
                                        ),
                                      );
                                    },
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.only(top: 6, bottom: 12),
                                      minimumSize: Size.zero,
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    child: const Text(
                                      "Forgot password?",
                                      style: TextStyle(
                                        fontFamily: 'Inter',
                                        color: Color(0xFFB88235),
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),

                                // Dark Pill "Sign In" Button with Gold Arrow
                                GestureDetector(
                                  onTap: isLoading ? null : login,
                                  child: Container(
                                    height: 52,
                                    decoration: BoxDecoration(
                                      gradient: const LinearGradient(
                                        colors: [Color(0xFF262320), Color(0xFF161413)],
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                      ),
                                      borderRadius: BorderRadius.circular(26),
                                      boxShadow: const [
                                        BoxShadow(
                                          color: Color(0x35000000),
                                          blurRadius: 14,
                                          offset: Offset(0, 5),
                                        ),
                                      ],
                                    ),
                                    child: isLoading
                                        ? const Center(
                                            child: SizedBox(
                                              width: 20,
                                              height: 20,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2.2,
                                                color: Colors.white,
                                              ),
                                            ),
                                          )
                                        : Stack(
                                            alignment: Alignment.center,
                                            children: [
                                              const Center(
                                                child: Text(
                                                  "Sign In",
                                                  style: TextStyle(
                                                    fontFamily: 'Inter',
                                                    color: Colors.white,
                                                    fontSize: 15,
                                                    fontWeight: FontWeight.w600,
                                                    letterSpacing: 0.1,
                                                  ),
                                                ),
                                              ),
                                              Positioned(
                                                right: 7,
                                                child: Container(
                                                  width: 38,
                                                  height: 38,
                                                  decoration: const BoxDecoration(
                                                    shape: BoxShape.circle,
                                                    gradient: LinearGradient(
                                                      colors: [Color(0xFFE8BA60), Color(0xFFC79237)],
                                                      begin: Alignment.topLeft,
                                                      end: Alignment.bottomRight,
                                                    ),
                                                  ),
                                                  child: const Icon(
                                                    Icons.arrow_forward_rounded,
                                                    color: Color(0xFF1D170A),
                                                    size: 18,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                  ),
                                ),
                                const SizedBox(height: 18),

                                // OR Divider
                                const Row(
                                  children: [
                                    Expanded(
                                      child: Divider(
                                        color: Color(0xFFE5DDD2),
                                        thickness: 1,
                                      ),
                                    ),
                                    Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 14),
                                      child: Text(
                                        "OR",
                                        style: TextStyle(
                                          fontFamily: 'Inter',
                                          color: Color(0xFFA8A196),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          letterSpacing: 1.2,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Divider(
                                        color: Color(0xFFE5DDD2),
                                        thickness: 1,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 18),

                                // Continue with Google Button
                                GestureDetector(
                                  onTap: isGoogleLoading ? null : _handleGoogleSignIn,
                                  child: Container(
                                    height: 48,
                                    padding: const EdgeInsets.symmetric(horizontal: 14),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFBF8F4),
                                      borderRadius: BorderRadius.circular(24),
                                      border: Border.all(
                                        color: const Color(0xFFE5DDD2),
                                        width: 1.2,
                                      ),
                                    ),
                                    child: isGoogleLoading
                                        ? const Center(
                                            child: SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2.0,
                                                color: Color(0xFF423D37),
                                              ),
                                            ),
                                          )
                                        : Row(
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              CustomPaint(
                                                size: const Size(18, 18),
                                                painter: GoogleLogoPainter(),
                                              ),
                                              const SizedBox(width: 10),
                                              const Flexible(
                                                child: Text(
                                                  "Continue with Google",
                                                  overflow: TextOverflow.ellipsis,
                                                  maxLines: 1,
                                                  style: TextStyle(
                                                    fontFamily: 'Inter',
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: Color(0xFF2B2723),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                  ),
                                ),
                                const SizedBox(height: 12),

                                // Sign in with Biometrics (only active when valid local credential & strong hardware exist)
                                if (_biometricsLoaded && _enrolledAccounts.isNotEmpty) ...[
                                  Opacity(
                                    opacity: _hardwareBioSupported ? 1.0 : 0.55,
                                    child: GestureDetector(
                                      onTap: isBiometricLoading ? null : _handleBiometricAuth,
                                      child: Container(
                                        height: 48,
                                        padding: const EdgeInsets.symmetric(horizontal: 14),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFFBF8F4),
                                          borderRadius: BorderRadius.circular(24),
                                          border: Border.all(
                                            color: const Color(0xFFE5DDD2),
                                            width: 1.2,
                                          ),
                                        ),
                                        child: isBiometricLoading
                                            ? const Center(
                                                child: SizedBox(
                                                  width: 18,
                                                  height: 18,
                                                  child: CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                    color: Color(0xFF4A443D),
                                                  ),
                                                ),
                                              )
                                            : Row(
                                                mainAxisAlignment: MainAxisAlignment.center,
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  const Icon(
                                                    Icons.fingerprint_rounded,
                                                    size: 20,
                                                    color: Color(0xFF4A443D),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Flexible(
                                                    child: Text(
                                                      _enrolledAccounts.length == 1
                                                          ? "Sign in with Biometrics (${_enrolledAccounts.first.username.isNotEmpty ? _enrolledAccounts.first.username : _enrolledAccounts.first.email})"
                                                          : "Sign in with Biometrics (${_enrolledAccounts.length} accounts)",
                                                      overflow: TextOverflow.ellipsis,
                                                      maxLines: 1,
                                                      style: const TextStyle(
                                                        fontFamily: 'Inter',
                                                        fontSize: 13.5,
                                                        fontWeight: FontWeight.w600,
                                                        color: Color(0xFF2B2723),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  if (_enrolledAccounts.length == 1)
                                    Align(
                                      alignment: Alignment.center,
                                      child: TextButton(
                                        onPressed: () =>
                                            _confirmForgetAccount(_enrolledAccounts.first),
                                        style: TextButton.styleFrom(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 10, vertical: 2),
                                          minimumSize: Size.zero,
                                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        ),
                                        child: const Text(
                                          "Forget this account on device",
                                          style: TextStyle(
                                            fontFamily: 'Inter',
                                            fontSize: 11.5,
                                            color: Color(0xFF6B6258),
                                            decoration: TextDecoration.underline,
                                          ),
                                        ),
                                      ),
                                    ),
                                  const SizedBox(height: 12),
                                ] else
                                  const SizedBox(height: 8),

                                // Create Account Row
                                Wrap(
                                  alignment: WrapAlignment.center,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    const Text(
                                      "Don't have an account? ",
                                      style: TextStyle(
                                        fontFamily: 'Inter',
                                        color: Color(0xFF756F67),
                                        fontSize: 13.5,
                                      ),
                                    ),
                                    GestureDetector(
                                      onTap: () {
                                        Navigator.push(
                                          context,
                                          MaterialPageRoute(
                                            builder: (_) => const RegisterScreen(),
                                          ),
                                        );
                                      },
                                      child: const Text(
                                        "Create account >",
                                        style: TextStyle(
                                          fontFamily: 'Inter',
                                          color: Color(0xFFB88235),
                                          fontWeight: FontWeight.w600,
                                          fontSize: 13.5,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 24),

                      // Carousel Dots Indicator
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 16,
                            height: 5,
                            decoration: BoxDecoration(
                              color: const Color(0xFFD49B42),
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Container(
                            width: 5,
                            height: 5,
                            decoration: const BoxDecoration(
                              color: Color(0x66B0A89C),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Container(
                            width: 5,
                            height: 5,
                            decoration: const BoxDecoration(
                              color: Color(0x66B0A89C),
                              shape: BoxShape.circle,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // Bottom Tagline & Privacy Statement
                      Align(
                        alignment: Alignment.bottomRight,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 14,
                              height: 2,
                              decoration: BoxDecoration(
                                color: const Color(0xFFB88235),
                                borderRadius: BorderRadius.circular(1),
                              ),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              "Your connections.\nYour privacy.",
                              style: TextStyle(
                                fontFamily: 'Inter',
                                fontSize: 11.5,
                                height: 1.35,
                                color: Color(0xFF6E685F),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Custom painter for the TwoOfUs couple heart + keyhole logo
class TwoOfUsLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final paintStroke = Paint()
      ..color = const Color(0xFFE5B562)
      ..strokeWidth = 2.2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final paintFill = Paint()
      ..color = const Color(0xFFE5B562)
      ..style = PaintingStyle.fill;

    // Two Heads (Circles)
    final leftHeadCenter = Offset(w * 0.35, h * 0.22);
    final rightHeadCenter = Offset(w * 0.65, h * 0.22);
    final headRadius = w * 0.115;

    canvas.drawCircle(leftHeadCenter, headRadius, paintStroke);
    canvas.drawCircle(rightHeadCenter, headRadius, paintStroke);

    // Heart Body Path
    final heartPath = Path();
    heartPath.moveTo(w * 0.50, h * 0.44); // Top center dip

    // Left lobe down to tip
    heartPath.cubicTo(
      w * 0.40, h * 0.33,
      w * 0.12, h * 0.42,
      w * 0.18, h * 0.64,
    );
    heartPath.cubicTo(
      w * 0.22, h * 0.77,
      w * 0.38, h * 0.85,
      w * 0.50, h * 0.90, // Bottom tip
    );

    // Right lobe back up to center dip
    heartPath.cubicTo(
      w * 0.62, h * 0.85,
      w * 0.78, h * 0.77,
      w * 0.82, h * 0.64,
    );
    heartPath.cubicTo(
      w * 0.88, h * 0.42,
      w * 0.60, h * 0.33,
      w * 0.50, h * 0.44,
    );

    canvas.drawPath(heartPath, paintStroke);

    // Center Keyhole
    final keyholeCircleCenter = Offset(w * 0.50, h * 0.60);
    final keyholeCircleRadius = w * 0.055;
    canvas.drawCircle(keyholeCircleCenter, keyholeCircleRadius, paintFill);

    final keyholePath = Path();
    keyholePath.moveTo(w * 0.47, h * 0.62);
    keyholePath.lineTo(w * 0.45, h * 0.73);
    keyholePath.lineTo(w * 0.55, h * 0.73);
    keyholePath.lineTo(w * 0.53, h * 0.62);
    keyholePath.close();

    canvas.drawPath(keyholePath, paintFill);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
