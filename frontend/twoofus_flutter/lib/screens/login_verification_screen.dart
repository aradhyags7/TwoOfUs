import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';

import '../services/api_service.dart';

class LoginBackground extends StatelessWidget {
  const LoginBackground({super.key});

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/images/login_bg.png',
    fit: BoxFit.cover,
    errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFFF7F2EB)),
  );
}

class LoginVerificationScreen extends StatefulWidget {
  const LoginVerificationScreen({super.key, required this.tempToken});
  final String tempToken;

  @override
  State<LoginVerificationScreen> createState() =>
      _LoginVerificationScreenState();
}

class _LoginVerificationScreenState extends State<LoginVerificationScreen> {
  final _code = TextEditingController();
  Timer? _timer;
  int _seconds = 0;
  bool _sending = false;
  bool _verifying = false;
  String? _error;
  String? _email;
  bool get _busy => _sending || _verifying;

  @override
  void dispose() {
    _timer?.cancel();
    _code.dispose();
    super.dispose();
  }

  Future<void> _verify() async {
    if (_busy) return;
    final code = _code.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Enter your verification code.');
      return;
    }
    setState(() {
      _verifying = true;
      _error = null;
    });
    final result = await ApiService.verify2FALogin(
      tempToken: widget.tempToken,
      code: code,
    );
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    if (result?['access_token'] != null) {
      Navigator.of(context).pop(result);
      return;
    }
    setState(() {
      _verifying = false;
      _error = result?['error']?.toString() ?? 'Check the code and try again.';
    });
  }

  Future<void> _sendEmail() async {
    if (_busy || _seconds > 0) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final result = await ApiService.send2FAEmailCode(
      tempToken: widget.tempToken,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (result == null || result.containsKey('error')) {
        _error =
            result?['error']?.toString() ?? 'Could not send a code. Try again.';
        return;
      }
      _email = result['email']?.toString() ?? 'your email';
      _seconds = 60;
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        setState(() => _seconds = 60 - timer.tick);
        if (_seconds <= 0) {
          _seconds = 0;
          timer.cancel();
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF211D19);
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: LoginBackground()),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 16,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 400),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () => Navigator.of(context).pop(),
                          style: TextButton.styleFrom(
                            foregroundColor: ink,
                            backgroundColor: const Color(0xE6FAF7F2),
                          ),
                          icon: const Icon(Icons.arrow_back_rounded, size: 20),
                          label: const Text('Back to sign in'),
                        ),
                      ),
                      const SizedBox(height: 16),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 24,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xEBFAF7F2),
                              border: Border.all(color: Colors.white),
                              borderRadius: BorderRadius.circular(28),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                const Align(
                                  alignment: Alignment.centerLeft,
                                  child: Icon(
                                    Icons.shield_outlined,
                                    size: 34,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                const Text(
                                  'Verify your sign-in',
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  _email == null
                                      ? 'Enter the code from your authenticator app or use a backup code.'
                                      : 'Enter the code sent to $_email.',
                                  style: const TextStyle(
                                    fontFamily: 'Inter',
                                    height: 1.45,
                                    color: Color(0xFF5E554E),
                                  ),
                                ),
                                const SizedBox(height: 22),
                                TextField(
                                  controller: _code,
                                  autofocus: true,
                                  readOnly: _verifying,
                                  autocorrect: false,
                                  enableSuggestions: false,
                                  autofillHints: const [
                                    AutofillHints.oneTimeCode,
                                  ],
                                  textInputAction: TextInputAction.done,
                                  onSubmitted: (_) => _verify(),
                                  onChanged: (_) {
                                    if (_error != null)
                                      setState(() => _error = null);
                                  },
                                  style: const TextStyle(
                                    color: ink,
                                    fontSize: 20,
                                    letterSpacing: 2,
                                  ),
                                  decoration: InputDecoration(
                                    filled: true,
                                    fillColor: Colors.white,
                                    hintText: 'Verification code',
                                    hintStyle: const TextStyle(
                                      color: Color(0xFF766C64),
                                      fontSize: 15,
                                      letterSpacing: 0,
                                    ),
                                    errorText: _error,
                                    errorMaxLines: 5,
                                    border: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(16),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 18),
                                FilledButton(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: ink,
                                    foregroundColor: Colors.white,
                                    minimumSize: const Size(0, 50),
                                  ),
                                  onPressed: _busy ? null : _verify,
                                  child: Text(
                                    _verifying
                                        ? 'Verifying…'
                                        : 'Verify & Continue',
                                  ),
                                ),
                                const SizedBox(height: 6),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    foregroundColor: ink,
                                    disabledForegroundColor: const Color(
                                      0xFF665E55,
                                    ),
                                  ),
                                  onPressed: _busy || _seconds > 0
                                      ? null
                                      : _sendEmail,
                                  child: Text(
                                    _sending
                                        ? 'Sending…'
                                        : _seconds > 0
                                        ? 'Resend email code in ${_seconds}s'
                                        : 'Send code by email',
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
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
