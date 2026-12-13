import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/api_service.dart';
import '../utils/app_feedback.dart';
import 'login_screen.dart';

// ─────────────────────────────────────────────────────────────────────────────
// TwoOfUs — Forgot Password & Password Recovery Screen
// Matches the scenic warm-cream aesthetic of LoginScreen & RegisterScreen.
// ─────────────────────────────────────────────────────────────────────────────

class ForgotPasswordScreen extends StatefulWidget {
  final String? initialEmailOrUsername;

  const ForgotPasswordScreen({super.key, this.initialEmailOrUsername});

  @override
  State<ForgotPasswordScreen> createState() => _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends State<ForgotPasswordScreen> {
  final _emailCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  final _newPassCtrl = TextEditingController();
  final _confirmPassCtrl = TextEditingController();

  final _emailFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _newPassFocus = FocusNode();
  final _confirmPassFocus = FocusNode();

  int _currentStep = 1; // 1: Request code, 2: Enter code & new pass, 3: Success
  bool _isLoading = false;
  bool _isNewPassVisible = false;
  bool _isConfirmPassVisible = false;
  String? _targetEmail;
  String? _errorMessage;

  // 60-second cooldown timer for resending email code
  int _resendCooldown = 0;
  Timer? _resendTimer;

  static const _creamBg = Color(0xFFF7F2EB);
  static const _cardColor = Color(0xFFFAF7F2);
  static const _pillFill = Color(0xFFF4EFE6);
  static const _pillBorder = Color(0xFFE2DBD0);
  static const _inkPrimary = Color(0xFF1E1A17);
  static const _inkCard = Color(0xFF1C1A17);
  static const _inkLabel = Color(0xFF423D37);
  static const _inkMuted = Color(0xFF7D776F);
  static const _inkSubtitle = Color(0xFF756F67);
  static const _iconMuted = Color(0xFF8A8277);
  static const _hintColor = Color(0xFFA39A8F);
  static const _goldAccent = Color(0xFFB88235);
  static const _dangerRed = Color(0xFFBA3838);

  @override
  void initState() {
    super.initState();
    if (widget.initialEmailOrUsername != null &&
        widget.initialEmailOrUsername!.isNotEmpty) {
      _emailCtrl.text = widget.initialEmailOrUsername!;
    }
    _emailCtrl.addListener(_clearErrorOnEdit);
    _codeCtrl.addListener(_clearErrorOnEdit);
    _newPassCtrl.addListener(_clearErrorOnEdit);
    _confirmPassCtrl.addListener(_clearErrorOnEdit);
  }

  void _clearErrorOnEdit() {
    if (_errorMessage != null) {
      setState(() => _errorMessage = null);
    }
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _codeCtrl.dispose();
    _newPassCtrl.dispose();
    _confirmPassCtrl.dispose();
    _emailFocus.dispose();
    _codeFocus.dispose();
    _newPassFocus.dispose();
    _confirmPassFocus.dispose();
    _resendTimer?.cancel();
    super.dispose();
  }

  void _startResendTimer() {
    setState(() => _resendCooldown = 60);
    _resendTimer?.cancel();
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      if (_resendCooldown <= 1) {
        timer.cancel();
        setState(() => _resendCooldown = 0);
      } else {
        setState(() => _resendCooldown--);
      }
    });
  }

  Future<void> _requestCode() async {
    HapticFeedback.lightImpact();
    if (_resendCooldown > 0 && _currentStep == 2) return;
    final query = _emailCtrl.text.trim();
    if (query.isEmpty) {
      setState(() => _errorMessage = "Please enter your email or username");
      AppFeedback.showError(context, "Please enter your email or username");
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final res = await ApiService.requestPasswordReset(query);
    if (!mounted) return;
    setState(() => _isLoading = false);

    if (res != null && res["success"] == true) {
      setState(() {
        _targetEmail = res["masked_email"] ?? query;
        _currentStep = 2;
      });
      _startResendTimer();
      AppFeedback.showSuccess(
        context,
        "A 6-digit reset code has been sent to ${_targetEmail ?? 'your email'}",
        title: "Code Dispatched",
      );
    } else {
      final err = res?["error"] ??
          "Failed to send reset code. Please check your credentials.";
      setState(() => _errorMessage = err);
      AppFeedback.showError(context, err);
    }
  }

  Future<void> _verifyAndReset() async {
    HapticFeedback.lightImpact();
    final query = _emailCtrl.text.trim();
    final code = _codeCtrl.text.trim();
    final newPass = _newPassCtrl.text.trim();
    final confirmPass = _confirmPassCtrl.text.trim();

    if (code.isEmpty || code.length != 6) {
      setState(
          () => _errorMessage = "Please enter the 6-digit verification code");
      AppFeedback.showError(
          context, "Please enter the 6-digit verification code");
      return;
    }

    if (newPass.length < 6) {
      setState(
          () => _errorMessage = "Password must be at least 6 characters long");
      AppFeedback.showError(
          context, "Password must be at least 6 characters long");
      return;
    }

    if (newPass != confirmPass) {
      setState(() => _errorMessage = "Passwords do not match");
      AppFeedback.showError(context, "Passwords do not match");
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final res = await ApiService.resetPassword(
      emailOrUsername: query,
      resetCode: code,
      newPassword: newPass,
    );

    if (!mounted) return;
    setState(() => _isLoading = false);

    if (res != null && res["success"] == true) {
      _resendTimer?.cancel();
      setState(() => _currentStep = 3);
      AppFeedback.showSuccess(
        context,
        "Your password has been reset successfully.",
        title: "Success",
      );
    } else {
      final err =
          res?["error"] ?? "Invalid or expired code. Please try again.";
      setState(() => _errorMessage = err);
      AppFeedback.showError(context, err);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _creamBg,
      body: Stack(
        children: [
          // Background scenic mountain landscape matching Login & Register screens
          Positioned.fill(
            child: Image.asset(
              'assets/images/login_bg.png',
              fit: BoxFit.cover,
              errorBuilder: (context, error, stackTrace) => const ColoredBox(
                color: _creamBg,
              ),
            ),
          ),

          // Main scrollable content
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Circular frosted Back Button at Top-Left (matching RegisterScreen)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: GestureDetector(
                          onTap: () {
                            if (_currentStep == 2) {
                              setState(() {
                                _errorMessage = null;
                                _currentStep = 1;
                              });
                            } else {
                              Navigator.pop(context);
                            }
                          },
                          child: Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: _cardColor.withValues(alpha: 0.9),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.85),
                                width: 1,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x10000000),
                                  blurRadius: 10,
                                  offset: Offset(0, 3),
                                ),
                              ],
                            ),
                            child: const Icon(
                              Icons.arrow_back_ios_new_rounded,
                              color: _inkPrimary,
                              size: 15,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),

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
                                color: Colors.black.withValues(alpha: 0.18),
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
                          color: _inkPrimary,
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
                          color: _inkSubtitle,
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
                            padding: const EdgeInsets.symmetric(
                                horizontal: 22, vertical: 24),
                            decoration: BoxDecoration(
                              color: _cardColor.withValues(alpha: 0.92),
                              borderRadius: BorderRadius.circular(28),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.85),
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
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 240),
                              child: _buildCurrentStep(),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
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

  Widget _buildCurrentStep() {
    switch (_currentStep) {
      case 1:
        return _buildStep1Request();
      case 2:
        return _buildStep2VerifyAndReset();
      case 3:
      default:
        return _buildStep3Success();
    }
  }

  Widget _buildStep1Request() {
    return Column(
      key: const ValueKey("step1"),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          "Reset Your Password",
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: _inkCard,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          "Enter your registered email or username. We'll send a 6-digit verification code.",
          style: TextStyle(
            fontFamily: 'Inter',
            color: _inkMuted,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 20),

        if (_errorMessage != null) ...[
          _buildErrorBanner(_errorMessage!),
          const SizedBox(height: 14),
        ],

        _buildPillInput(
          controller: _emailCtrl,
          focusNode: _emailFocus,
          label: "Email or Username",
          hintText: "Enter your email or username",
          prefixIcon: Icons.mail_outline_rounded,
          keyboardType: TextInputType.emailAddress,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _requestCode(),
        ),
        const SizedBox(height: 22),

        _buildPrimaryActionButton(
          text: "Send Verification Code",
          isLoading: _isLoading,
          onTap: _requestCode,
        ),
        const SizedBox(height: 16),

        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 4,
          runSpacing: 4,
          children: [
            const Text(
              "Remembered your password?",
              style: TextStyle(
                fontFamily: 'Inter',
                color: _inkMuted,
                fontSize: 13,
              ),
            ),
            GestureDetector(
              onTap: () => Navigator.pop(context),
              child: const Text(
                "Sign In",
                style: TextStyle(
                  fontFamily: 'Inter',
                  color: _goldAccent,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildStep2VerifyAndReset() {
    return Column(
      key: const ValueKey("step2"),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          "Check Your Email",
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: _inkCard,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          "We sent a 6-digit code to ${_targetEmail ?? 'your email'}.\nEnter it below along with your new password.",
          style: const TextStyle(
            fontFamily: 'Inter',
            color: _inkMuted,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 20),

        if (_errorMessage != null) ...[
          _buildErrorBanner(_errorMessage!),
          const SizedBox(height: 14),
        ],

        _buildPillInput(
          controller: _codeCtrl,
          focusNode: _codeFocus,
          label: "6-Digit Verification Code",
          hintText: "e.g. 123456",
          prefixIcon: Icons.pin_outlined,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 14),

        _buildPillInput(
          controller: _newPassCtrl,
          focusNode: _newPassFocus,
          label: "New Password",
          hintText: "Minimum 6 characters",
          prefixIcon: Icons.lock_outline_rounded,
          obscureText: !_isNewPassVisible,
          onToggleObscure: () =>
              setState(() => _isNewPassVisible = !_isNewPassVisible),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 14),

        _buildPillInput(
          controller: _confirmPassCtrl,
          focusNode: _confirmPassFocus,
          label: "Confirm New Password",
          hintText: "Re-enter new password",
          prefixIcon: Icons.check_circle_outline_rounded,
          obscureText: !_isConfirmPassVisible,
          onToggleObscure: () =>
              setState(() => _isConfirmPassVisible = !_isConfirmPassVisible),
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _verifyAndReset(),
        ),
        const SizedBox(height: 12),

        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed:
                (_resendCooldown > 0 || _isLoading) ? null : _requestCode,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(
              Icons.replay_rounded,
              size: 15,
              color: _resendCooldown > 0 ? _hintColor : _goldAccent,
            ),
            label: Text(
              _resendCooldown > 0
                  ? "Resend code in ${_resendCooldown}s"
                  : "Resend code",
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 12.5,
                color: _resendCooldown > 0 ? _hintColor : _goldAccent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),

        _buildPrimaryActionButton(
          text: "Set New Password",
          isLoading: _isLoading,
          onTap: _verifyAndReset,
        ),
      ],
    );
  }

  Widget _buildStep3Success() {
    return Column(
      key: const ValueKey("step3"),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              color: const Color(0xFF2E7D4F).withValues(alpha: 0.12),
              shape: BoxShape.circle,
              border: Border.all(
                color: const Color(0xFF2E7D4F).withValues(alpha: 0.35),
                width: 1.5,
              ),
            ),
            alignment: Alignment.center,
            child: const Icon(
              Icons.check_rounded,
              color: Color(0xFF2E7D4F),
              size: 30,
            ),
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          "Password Reset Complete!",
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: _inkCard,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          "Your password has been successfully updated. You can now sign in using your new credentials.",
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'Inter',
            color: _inkMuted,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 24),

        _buildPrimaryActionButton(
          text: "Sign In Now",
          isLoading: false,
          onTap: () => Navigator.pop(context),
        ),
      ],
    );
  }

  Widget _buildPillInput({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String label,
    required String hintText,
    required IconData prefixIcon,
    TextInputType keyboardType = TextInputType.text,
    TextInputAction textInputAction = TextInputAction.next,
    bool obscureText = false,
    VoidCallback? onToggleObscure,
    ValueChanged<String>? onSubmitted,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontFamily: 'Inter',
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: _inkLabel,
          ),
        ),
        const SizedBox(height: 7),
        Container(
          height: 48,
          decoration: BoxDecoration(
            color: _pillFill,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _pillBorder, width: 1),
          ),
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            keyboardType: keyboardType,
            textInputAction: textInputAction,
            obscureText: obscureText,
            onSubmitted: onSubmitted,
            cursorColor: _goldAccent,
            style: const TextStyle(
              fontFamily: 'Inter',
              fontSize: 14,
              color: _inkPrimary,
            ),
            decoration: InputDecoration(
              hintText: hintText,
              hintStyle: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 13.5,
                color: _hintColor,
              ),
              prefixIcon: Icon(prefixIcon, size: 19, color: _iconMuted),
              suffixIcon: onToggleObscure == null
                  ? null
                  : IconButton(
                      icon: Icon(
                        obscureText
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 19,
                        color: _iconMuted,
                      ),
                      onPressed: onToggleObscure,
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
      ],
    );
  }

  Widget _buildPrimaryActionButton({
    required String text,
    required bool isLoading,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: isLoading ? null : onTap,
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
                  Center(
                    child: Text(
                      text,
                      style: const TextStyle(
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
    );
  }

  Widget _buildErrorBanner(String message) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: _dangerRed.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: _dangerRed.withValues(alpha: 0.35),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline_rounded,
            color: _dangerRed,
            size: 16,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontFamily: 'Inter',
                color: _dangerRed,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
