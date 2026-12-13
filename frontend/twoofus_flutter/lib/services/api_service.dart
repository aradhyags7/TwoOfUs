import 'dart:convert';
import 'package:http/http.dart' as http;
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../main.dart';
import '../utils/session.dart';

class ApiService {
  static const String productionServerUrl = "https://twoofus.onrender.com";
  static const bool allowsDeveloperServer = kDebugMode;
  static const String _serverPrefKey = "custom_server_base_url";
  static const String _lastWorkingPrefKey = "last_working_server_url";
  static String? _customBaseUrl;
  static String? _discoveredBaseUrl;
  static bool _isDiscovering = false;

  /// Exact fail-closed HTTP 400 error strings from backend main.py requiring an app update
  static const List<String> failClosedErrorStrings = [
    "Unencrypted media uploads are rejected. End-to-end encryption is required.",
    "Unencrypted user content is rejected. End-to-end encryption is required.",
    "Encrypted media uploads cannot have empty encrypted_media_key",
    "Encrypted media uploads cannot have empty encryption_nonce",
    "Encrypted messages must include a valid encryption nonce",
    "Encrypted messages must include ciphertext content",
  ];

  static void Function()? onUpdateRequired;
  static bool _isUpdateDialogShowing = false;

  /// Determines if a response body indicates that legacy/unencrypted client behavior was rejected
  static bool isUpdateRequiredError(String responseBody) {
    for (final err in failClosedErrorStrings) {
      if (responseBody.contains(err)) {
        return true;
      }
    }
    return false;
  }

  /// Inspects response for fail-closed 400 rejection and triggers the update dialog
  static void checkFailClosedError(int statusCode, String body, [BuildContext? context]) {
    if (statusCode == 400 && isUpdateRequiredError(body)) {
      if (onUpdateRequired != null) {
        onUpdateRequired!();
      }
      showUpdateRequiredDialog(context);
    }
  }

  /// Displays a non-dismissible or clear Update Required dialog informing the user to update
  static Future<void> showUpdateRequiredDialog([BuildContext? context]) async {
    final ctx = context ?? navigatorKey.currentContext;
    if (ctx == null || _isUpdateDialogShowing) return;

    _isUpdateDialogShowing = true;
    try {
      await showDialog<void>(
        context: ctx,
        barrierDismissible: false,
        builder: (BuildContext dCtx) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Row(
              children: [
                Icon(Icons.system_update_rounded, color: Color(0xFFFF2D75)),
                SizedBox(width: 10),
                Text('Update Required', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              ],
            ),
            content: const Text(
              'This version of TwoOfUs is outdated. Secure end-to-end encryption is strictly required by the server to send messages and media.\n\nPlease update to the latest version of the app to continue.',
              style: TextStyle(fontSize: 14, height: 1.4),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  _isUpdateDialogShowing = false;
                  Navigator.of(dCtx).pop();
                },
                child: const Text('OK', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ],
          );
        },
      );
    } finally {
      _isUpdateDialogShowing = false;
    }
  }

  /// Loads configured custom server address on app startup and triggers background discovery
  static Future<void> initServerConfig() async {
    if (!allowsDeveloperServer) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _customBaseUrl = prefs.getString(_serverPrefKey);
      _discoveredBaseUrl = prefs.getString(_lastWorkingPrefKey);
      
      // If cached URL was a local IP that is no longer reachable, clear it so production cloud is used
      if (_customBaseUrl != null && (_customBaseUrl!.contains("10.") || _customBaseUrl!.contains("192.168.") || _customBaseUrl!.contains("127.0.0.1") || _customBaseUrl!.contains("10.0.2.2"))) {
        final isAlive = await _probeCandidate(_customBaseUrl!, timeoutMs: 700);
        if (!isAlive) {
          _customBaseUrl = null;
          await prefs.remove(_serverPrefKey);
        }
      }
      if (_discoveredBaseUrl != null && (_discoveredBaseUrl!.contains("10.") || _discoveredBaseUrl!.contains("192.168.") || _discoveredBaseUrl!.contains("127.0.0.1") || _discoveredBaseUrl!.contains("10.0.2.2"))) {
        final isAlive = await _probeCandidate(_discoveredBaseUrl!, timeoutMs: 700);
        if (!isAlive) {
          _discoveredBaseUrl = null;
          await prefs.remove(_lastWorkingPrefKey);
        }
      }

      // Auto-discover in background if no custom base URL is explicitly forced
      if (_customBaseUrl == null || _customBaseUrl!.isEmpty) {
        autoDiscoverServer();
      }
    } catch (_) {}
  }

  /// Sets and persists custom backend base URL
  static Future<void> setCustomBaseUrl(String? url) async {
    if (!allowsDeveloperServer) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (url == null || url.trim().isEmpty) {
        _customBaseUrl = null;
        await prefs.remove(_serverPrefKey);
      } else {
        String cleanUrl = url.trim();
        if (!cleanUrl.startsWith("http://") && !cleanUrl.startsWith("https://")) {
          cleanUrl = "https://$cleanUrl";
        }
        if (cleanUrl.endsWith("/")) {
          cleanUrl = cleanUrl.substring(0, cleanUrl.length - 1);
        }
        _customBaseUrl = cleanUrl;
        await prefs.setString(_serverPrefKey, cleanUrl);
      }
    } catch (_) {}
  }

  /// Live test connection to backend
  static Future<bool> testConnection([String? testUrl]) async {
    try {
      String target = allowsDeveloperServer ? (testUrl ?? baseUrl) : baseUrl;
      if (!target.startsWith("http://") && !target.startsWith("https://")) {
        target = "https://$target";
      }
      if (target.endsWith("/")) {
        target = target.substring(0, target.length - 1);
      }
      final res = await http.get(Uri.parse("$target/health")).timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        try {
          final body = jsonDecode(res.body);
          if (body is Map && (body["app"] == "TwoOfUs" || body["status"] == "ok")) {
            return true;
          }
        } catch (_) {}
      }
      final pingRes = await http.get(Uri.parse("$target/ping")).timeout(const Duration(seconds: 15));
      if (pingRes.statusCode == 200) {
        try {
          final body = jsonDecode(pingRes.body);
          if (body is Map && (body["app"] == "TwoOfUs" || body["status"] == "ok")) {
            return true;
          }
        } catch (_) {}
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Fast parallel candidate probing & subnet scanning to discover server on any network
  static Future<String?> autoDiscoverServer({bool forceScan = false}) async {
    if (!allowsDeveloperServer) return null;
    if (_isDiscovering) return _discoveredBaseUrl;
    _isDiscovering = true;
    try {
      // 1. If custom URL is explicitly set, check if it works
      if (_customBaseUrl != null && _customBaseUrl!.isNotEmpty) {
        if (await _probeCandidate(_customBaseUrl!)) {
          _isDiscovering = false;
          return _customBaseUrl;
        }
      }

      // 2. Fast candidate list: production cloud first, then last known, emulator, etc.
      // 2. Check production cloud first with 3500ms timeout (handles mobile cellular & cloud latency)
      if (await _probeCandidate(productionServerUrl, timeoutMs: 3500)) {
        await _saveWorkingUrl(productionServerUrl);
        _isDiscovering = false;
        return productionServerUrl;
      }

      // Fast local candidates if cloud is unreachable
      final List<String> fastCandidates = [];
      if (_discoveredBaseUrl != null && _discoveredBaseUrl!.isNotEmpty && _discoveredBaseUrl != productionServerUrl) {
        fastCandidates.add(_discoveredBaseUrl!);
      }
      fastCandidates.addAll([
        "http://10.20.9.103:8000",
        "http://10.0.2.2:8000",
        "http://127.0.0.1:8000",
        "http://localhost:8000",
      ]);

      for (final candidate in fastCandidates) {
        if (await _probeCandidate(candidate, timeoutMs: 800)) {
          await _saveWorkingUrl(candidate);
          _isDiscovering = false;
          return candidate;
        }
      }

      // 3. Scan dynamic local Wi-Fi / Hotspot network interfaces
      final dynamicCandidates = <String>{};
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            final ip = addr.address;
            final lastDot = ip.lastIndexOf('.');
            if (lastDot != -1) {
              final prefix = ip.substring(0, lastDot + 1);
              // Common host / router / hotspot server IPs
              dynamicCandidates.add("http://${prefix}1:8000");
              dynamicCandidates.add("http://${prefix}2:8000");
              dynamicCandidates.add("http://${prefix}100:8000");
              dynamicCandidates.add("http://${prefix}101:8000");
              dynamicCandidates.add("http://${prefix}102:8000");
              dynamicCandidates.add("http://${prefix}103:8000");
              dynamicCandidates.add("http://${prefix}104:8000");
              dynamicCandidates.add("http://${prefix}105:8000");
              dynamicCandidates.add("http://${prefix}106:8000");
              dynamicCandidates.add("http://${prefix}107:8000");
              dynamicCandidates.add("http://${prefix}108:8000");
              dynamicCandidates.add("http://${prefix}109:8000");
              dynamicCandidates.add("http://${prefix}110:8000");
              dynamicCandidates.add("http://$ip:8000");
            }
          }
        }
      } catch (_) {}

      if (dynamicCandidates.isNotEmpty) {
        final results = await Future.wait(
          dynamicCandidates.map((url) async {
            final isAlive = await _probeCandidate(url, timeoutMs: 1000);
            return isAlive ? url : null;
          }),
        );
        for (final res in results) {
          if (res != null) {
            await _saveWorkingUrl(res);
            _isDiscovering = false;
            return res;
          }
        }
      }

      // 4. Full local subnet sweep (1-254) in concurrent chunks of 30
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            final ip = addr.address;
            final lastDot = ip.lastIndexOf('.');
            if (lastDot != -1) {
              final prefix = ip.substring(0, lastDot + 1);
              for (int start = 1; start < 255; start += 30) {
                final chunk = <String>[];
                for (int i = start; i < start + 30 && i < 255; i++) {
                  chunk.add("http://$prefix$i:8000");
                }
                final chunkResults = await Future.wait(
                  chunk.map((url) async {
                    final ok = await _probeCandidate(url, timeoutMs: 700);
                    return ok ? url : null;
                  }),
                );
                for (final found in chunkResults) {
                  if (found != null) {
                    await _saveWorkingUrl(found);
                    _isDiscovering = false;
                    return found;
                  }
                }
              }
            }
          }
        }
      } catch (_) {}

    } catch (_) {} finally {
      _isDiscovering = false;
    }
    return _discoveredBaseUrl;
  }

  static Future<bool> _probeCandidate(String url, {int timeoutMs = 900}) async {
    try {
      final res = await http.get(Uri.parse("$url/health")).timeout(Duration(milliseconds: timeoutMs));
      if (res.statusCode == 200) {
        try {
          final body = jsonDecode(res.body);
          if (body is Map && (body["app"] == "TwoOfUs" || body["status"] == "ok")) {
            return true;
          }
        } catch (_) {}
      }
      final pingRes = await http.get(Uri.parse("$url/ping")).timeout(Duration(milliseconds: timeoutMs));
      if (pingRes.statusCode == 200) {
        try {
          final body = jsonDecode(pingRes.body);
          if (body is Map && (body["app"] == "TwoOfUs" || body["status"] == "ok")) {
            return true;
          }
        } catch (_) {}
      }
    } catch (_) {}
    return false;
  }

  static Future<void> _saveWorkingUrl(String url) async {
    _discoveredBaseUrl = url;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastWorkingPrefKey, url);
    } catch (_) {}
  }

  static String get baseUrl {
    if (!allowsDeveloperServer) return productionServerUrl;
    if (_customBaseUrl != null && _customBaseUrl!.isNotEmpty) {
      return _customBaseUrl!;
    }
    if (_discoveredBaseUrl != null && _discoveredBaseUrl!.isNotEmpty) {
      return _discoveredBaseUrl!;
    }
    return productionServerUrl;
  }

  /// Returns the corresponding WebSocket URL for real-time WebRTC call signaling
  static String get wsCallUrl {
    final base = baseUrl;
    final wsScheme = base.startsWith("https://") ? "wss://" : "ws://";
    final hostPath = base.replaceFirst(RegExp(r'^https?://'), '');
    return "$wsScheme$hostPath/ws/call";
  }

  static Future<Map<String, String>> _authHeaders({String? token, bool json = true}) async {
    final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
    final headers = <String, String>{};
    if (json) {
      headers['Content-Type'] = 'application/json';
    }
    if (effectiveToken.isNotEmpty) {
      headers['Authorization'] = 'Bearer $effectiveToken';
    }
    return headers;
  }

  static const Duration defaultTimeout = Duration(seconds: 35);

  @visibleForTesting
  static http.Client? testHttpClient;

  static Future<http.Response> _sendBiometricRequest(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Duration timeout = defaultTimeout,
  }) async {
    final client = testHttpClient ?? http.Client();
    try {
      switch (method) {
        case 'GET':
          return await client.get(uri, headers: headers).timeout(timeout);
        case 'DELETE':
          return await client.delete(uri, headers: headers).timeout(timeout);
        case 'POST':
        default:
          return await client.post(uri, headers: headers, body: body).timeout(timeout);
      }
    } finally {
      if (testHttpClient == null) {
        client.close();
      }
    }
  }

  static String _safeDetailFromResponse(http.Response response, String fallback) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['detail'] != null) {
        return decoded['detail'].toString();
      }
    } catch (_) {}
    return fallback;
  }

  // =========================
  // LOGIN
  // =========================
  static Future<Map<String, dynamic>?> login(
    String email,
    String password,
  ) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await http.post(
          Uri.parse('$baseUrl/login'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'email': email,
            'password': password,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Login failed (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          if (baseUrl != productionServerUrl) {
            _customBaseUrl = null;
            _discoveredBaseUrl = productionServerUrl;
            continue;
          }
          final discovered = await autoDiscoverServer();
          if (discovered != null) {
            continue;
          }
        }
        return {"error": "Cannot connect to server. Please check backend connection."};
      }
    }
    return {"error": "Cannot connect to server. Please check backend connection."};
  }

  // =========================
  // REGISTER
  // =========================
  static Future<Map<String, dynamic>?> register(
    String email,
    String username,
    String password,
  ) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await http.post(
          Uri.parse('$baseUrl/register'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'email': email,
            'username': username,
            'password': password,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Registration failed (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          if (baseUrl != productionServerUrl) {
            _customBaseUrl = null;
            _discoveredBaseUrl = productionServerUrl;
            continue;
          }
          final discovered = await autoDiscoverServer();
          if (discovered != null) {
            continue;
          }
        }
        return {"error": "Cannot connect to server. Please check backend connection."};
      }
    }
    return {"error": "Cannot connect to server. Please check backend connection."};
  }

  // =========================
  // GOOGLE SIGN-IN
  // =========================
  static Future<Map<String, dynamic>?> googleSignIn({
    String? idToken,
    String? accessToken,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final payload = <String, dynamic>{};
        if (idToken != null && idToken.isNotEmpty) {
          payload['id_token'] = idToken;
        }
        if (accessToken != null && accessToken.isNotEmpty) {
          payload['access_token'] = accessToken;
        }

        final response = await http.post(
          Uri.parse('$baseUrl/auth/google'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode(payload),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Google Sign-In failed (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          if (baseUrl != productionServerUrl) {
            _customBaseUrl = null;
            _discoveredBaseUrl = productionServerUrl;
            continue;
          }
          final discovered = await autoDiscoverServer();
          if (discovered != null) {
            continue;
          }
        }
        return {"error": "Cannot connect to server. Please check backend connection."};
      }
    }
    return {"error": "Cannot connect to server. Please check backend connection."};
  }

  // =========================
  // FORGOT & RESET PASSWORD
  // =========================

  static Future<Map<String, dynamic>?> requestPasswordReset(
    String emailOrUsername,
  ) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await http.post(
          Uri.parse('$baseUrl/forgot-password'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'email_or_username': emailOrUsername,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            final email = decoded['email'];
            String? masked = decoded['masked_email'] as String?;
            if (masked == null && email is String && email.contains('@')) {
              final parts = email.split('@');
              final local = parts[0];
              final prefix = local.length > 2 ? local.substring(0, 2) : local.substring(0, local.isNotEmpty ? 1 : 0);
              masked = '$prefix***@${parts[1]}';
            }
            return {
              ...decoded,
              'success': decoded['success'] ?? true,
              if (masked != null) 'masked_email': masked,
            };
          }
          return {'success': true};
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Request failed (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) {
            continue;
          }
        }
        return {"error": "Cannot connect to server. Please check backend connection."};
      }
    }
    return {"error": "Cannot connect to server. Please check backend connection."};
  }

  static Future<Map<String, dynamic>?> resetPassword({
    required String emailOrUsername,
    required String resetCode,
    required String newPassword,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await http.post(
          Uri.parse('$baseUrl/reset-password'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'email_or_username': emailOrUsername,
            'reset_code': resetCode,
            'new_password': newPassword,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            return {
              ...decoded,
              'success': decoded['success'] ?? true,
            };
          }
          return {'success': true};
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Reset failed (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) {
            continue;
          }
        }
        return {"error": "Cannot connect to server. Please check backend connection."};
      }
    }
    return {"error": "Cannot connect to server. Please check backend connection."};
  }

  // =========================
  // TWO-FACTOR AUTHENTICATION (2FA)
  // =========================
  static Future<Map<String, dynamic>?> setup2FA({String? token}) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final headers = await _authHeaders(token: token);
        final response = await http.post(
          Uri.parse('$baseUrl/2fa/setup'),
          headers: headers,
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Failed to setup 2FA"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) continue;
        }
        return {"error": "Cannot connect to server."};
      }
    }
    return {"error": "Cannot connect to server."};
  }

  static Future<Map<String, dynamic>?> send2FAEmailCode({
    String? tempToken,
    String? token,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final headers = await _authHeaders(token: token);
        final response = await http.post(
          Uri.parse('$baseUrl/2fa/email/send-code'),
          headers: headers,
          body: jsonEncode({
            if (tempToken != null) 'temp_token': tempToken,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Failed to send email verification code"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) continue;
        }
        return {"error": "Cannot connect to server."};
      }
    }
    return {"error": "Cannot connect to server."};
  }

  static Future<Map<String, dynamic>?> enable2FA({
    required String code,
    required List<String> backupCodes,
    String method = "totp",
    String? secret,
    String? token,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final headers = await _authHeaders(token: token);
        final response = await http.post(
          Uri.parse('$baseUrl/2fa/enable'),
          headers: headers,
          body: jsonEncode({
            'method': method,
            'code': code,
            if (secret != null) 'secret': secret,
            'backup_codes': backupCodes,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Failed to enable 2FA"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) continue;
        }
        return {"error": "Cannot connect to server."};
      }
    }
    return {"error": "Cannot connect to server."};
  }

  static Future<Map<String, dynamic>?> disable2FA({
    String? password,
    String? code,
    String? token,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final headers = await _authHeaders(token: token);
        final response = await http.post(
          Uri.parse('$baseUrl/2fa/disable'),
          headers: headers,
          body: jsonEncode({
            if (password != null) 'password': password,
            if (code != null) 'code': code,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Failed to disable 2FA"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) continue;
        }
        return {"error": "Cannot connect to server."};
      }
    }
    return {"error": "Cannot connect to server."};
  }

  static Future<Map<String, dynamic>?> verify2FALogin({
    required String tempToken,
    required String code,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await http.post(
          Uri.parse('$baseUrl/2fa/verify-login'),
          headers: {
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'temp_token': tempToken,
            'code': code,
          }),
        ).timeout(defaultTimeout);

        if (response.statusCode == 200) {
          return jsonDecode(response.body);
        } else {
          try {
            final err = jsonDecode(response.body);
            return {"error": err["detail"] ?? "Invalid 2FA code (${response.statusCode})"};
          } catch (_) {
            return {"error": "Server error (${response.statusCode})"};
          }
        }
      } catch (e) {
        if (attempt == 0) {
          final discovered = await autoDiscoverServer();
          if (discovered != null) continue;
        }
        return {"error": "Cannot connect to server."};
      }
    }
    return {"error": "Cannot connect to server."};
  }

  static Future<Map<String, dynamic>?> get2FAStatus({String? token}) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.get(
        Uri.parse('$baseUrl/2fa/status'),
        headers: headers,
      ).timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  // =========================
  // GENERATE PIN
  // =========================
  static Future<Map<String, dynamic>?> generatePin(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse('$baseUrl/generate-pin/$userId'),
        headers: headers,
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  // =========================
  // CONNECT BY PIN
  // =========================
  static Future<Map<String, dynamic>?> connectByPin(
    int userId,
    String pin, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/connect-by-pin'),
        headers: headers,
        body: jsonEncode({
          'user_id': userId,
          'pin_code': pin,
        }),
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  // =========================
  // GET CURRENT USER
  // =========================
  static Future<Map<String, dynamic>?> getMe(
    String token,
  ) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse('$baseUrl/me'),
        headers: headers,
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> getPairStatus(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse('$baseUrl/pair-status/$userId'),
        headers: headers,
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> unpair({String? token}) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/unpair'),
        headers: headers,
      );

      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  // =========================
  // E2EE PUBLIC KEYS
  // =========================
  static Future<bool> uploadPublicKey(String publicKey, {String? token}) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/keys/public'),
        headers: headers,
        body: jsonEncode({'public_key': publicKey}),
      ).timeout(const Duration(seconds: 5));
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<String?> fetchPublicKey(int userId, {String? token}) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse('$baseUrl/keys/$userId'),
        headers: headers,
      ).timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return data['public_key'] as String?;
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> sendMessage(
    int senderId,
    int receiverId,
    String content, {
    String? nonce,
    bool isEncrypted = false,
    List<int> mediaIds = const [],
    String? token,
  }) async =>
      await sendMessageWithId(
        senderId,
        receiverId,
        content,
        nonce: nonce,
        isEncrypted: isEncrypted,
        mediaIds: mediaIds,
        token: token,
      ) != null;

  static Future<int?> sendMessageWithId(
    int senderId,
    int receiverId,
    String content, {
    String? nonce,
    bool isEncrypted = false,
    List<int> mediaIds = const [],
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/send-message'),
        headers: headers,
        body: jsonEncode({
          'sender_id': senderId,
          'receiver_id': receiverId,
          'content': content,
          'nonce': nonce,
          'is_encrypted': isEncrypted,
          'media_ids': mediaIds,
        }),
      ).timeout(const Duration(seconds: 15));

      if (response.statusCode == 400) {
        checkFailClosedError(response.statusCode, response.body);
      }

      if (response.statusCode != 200) return null;
      final body = jsonDecode(response.body);
      return body is Map ? body['message_id'] as int? : null;
    } catch (e) {
      return null;
    }
  }

  // =========================
  // MEDIA UPLOAD & GALLERY
  // =========================
  static Future<List<Map<String, dynamic>>?> uploadMediaFiles(
    int receiverId,
    List<File> files,
    String token, {
    bool isEncrypted = false,
    bool isViewOnce = false,
    String? encryptedMediaKey,
    String? encryptionNonce,
    void Function(double progress)? onProgress,
  }) async {
    try {
      var uri = Uri.parse("$baseUrl/media/upload");
      var request = http.MultipartRequest('POST', uri);

      final authToken = token.isNotEmpty ? token : (await Session.getToken() ?? '');
      if (authToken.isEmpty) {
        return null;
      }
      request.headers['Authorization'] = 'Bearer $authToken';
      request.fields['receiver_id'] = receiverId.toString();
      request.fields['is_encrypted'] = isEncrypted ? 'true' : 'false';
      request.fields['is_view_once'] = isViewOnce ? 'true' : 'false';
      if (encryptedMediaKey != null) request.fields['encrypted_media_key'] = encryptedMediaKey;
      if (encryptionNonce != null) request.fields['encryption_nonce'] = encryptionNonce;

      for (var file in files) {
        request.files.add(
          await http.MultipartFile.fromPath(
            'files',
            file.path,
          ),
        );
      }

      final streamedResponse = await request.send();

      if (streamedResponse.statusCode == 200) {
        final responseBody = await streamedResponse.stream.bytesToString();
        final List<dynamic> list = jsonDecode(responseBody);
        return list.cast<Map<String, dynamic>>();
      } else {
        if (streamedResponse.statusCode == 400) {
          final responseBody = await streamedResponse.stream.bytesToString();
          checkFailClosedError(streamedResponse.statusCode, responseBody);
        }
        return null;
      }
    } catch (e) {
      return null;
    }
  }

  static String getMediaFileUrl(int mediaId) {
    return "$baseUrl/media/$mediaId/file";
  }

  static String getMediaThumbnailUrl(int mediaId) {
    return "$baseUrl/media/$mediaId/thumbnail";
  }

  static Future<Uint8List?> fetchAuthenticatedBytes(String url, String token) async {
    final client = http.Client();
    try {
      final uri = Uri.parse(url);
      if (uri.origin != Uri.parse(baseUrl).origin || uri.userInfo.isNotEmpty) {
        return null;
      }
      final authToken = token.isNotEmpty ? token : (await Session.getToken() ?? '');
      if (authToken.isEmpty) return null;
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $authToken';
      final response = await http.Response.fromStream(await client.send(request));
      if (response.statusCode == 200) {
        return response.bodyBytes;
      }
      return null;
    } catch (e) {
      return null;
    } finally {
      client.close();
    }
  }

  static Future<File?> downloadAuthenticatedFile(String url, String token, String filename) async {
    try {
      final bytes = await fetchAuthenticatedBytes(url, token);
      if (bytes != null) {
        final tempDir = Directory.systemTemp;
        final tempFile = File('${tempDir.path}/$filename');
        await tempFile.writeAsBytes(bytes);
        return tempFile;
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<List<dynamic>> getPairMediaGallery(
    int partnerId,
    String token, {
    String? mediaType,
    int limit = 20,
    int offset = 0,
  }) async {
    try {
      String url = "$baseUrl/media/pair/$partnerId?limit=$limit&offset=$offset";
      if (mediaType != null && mediaType.isNotEmpty) {
        url += "&media_type=$mediaType";
      }

      final authToken = token.isNotEmpty ? token : (await Session.getToken() ?? '');
      final response = await http.get(
        Uri.parse(url),
        headers: {
          'Authorization': 'Bearer $authToken',
        },
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  static Future<bool> deleteMediaItem(int mediaId, String token) async {
    try {
      final authToken = token.isNotEmpty ? token : (await Session.getToken() ?? '');
      final response = await http.delete(
        Uri.parse("$baseUrl/media/$mediaId"),
        headers: {
          'Authorization': 'Bearer $authToken',
        },
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<List<dynamic>?> getMessages(
    int user1,
    int user2, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse('$baseUrl/messages/$user1/$user2'),
        headers: headers,
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> deleteMessage(
    int messageId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.delete(
        Uri.parse('$baseUrl/messages/$messageId'),
        headers: headers,
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> clearConversation(
    int partnerId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.delete(
        Uri.parse('$baseUrl/messages/conversation/$partnerId'),
        headers: headers,
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> clearCallHistory(
    int partnerId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.delete(
        Uri.parse('$baseUrl/call/history/$partnerId'),
        headers: headers,
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> editMessage(
    int messageId,
    String newContent, {
    String? nonce,
    bool isEncrypted = false,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.put(
        Uri.parse('$baseUrl/messages/$messageId'),
        headers: headers,
        body: jsonEncode({
          'content': newContent,
          'nonce': nonce,
          'is_encrypted': isEncrypted,
        }),
      );

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> sendHeartbeat({String? token}) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.post(
        Uri.parse("$baseUrl/heartbeat"),
        headers: headers,
      ).timeout(const Duration(seconds: 4));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> sendOfflineStatus({String? token}) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.post(
        Uri.parse("$baseUrl/presence/offline"),
        headers: headers,
      ).timeout(const Duration(seconds: 4));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> sendTypingStatus({
    required int partnerId,
    required bool isTyping,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: true);
      final response = await http.post(
        Uri.parse("$baseUrl/typing"),
        headers: headers,
        body: jsonEncode({
          "partner_id": partnerId,
          "is_typing": isTyping,
        }),
      ).timeout(const Duration(seconds: 3));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> getOnlineStatus(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse("$baseUrl/user/$userId/status"),
        headers: headers,
      ).timeout(const Duration(seconds: 5));

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> getProfile(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await http.get(
        Uri.parse("$baseUrl/profile/$userId"),
        headers: headers,
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> updateProfile(
    int userId,
    String username,
    String bio,
    String birthday, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.put(
        Uri.parse("$baseUrl/profile/$userId"),
        headers: headers,
        body: jsonEncode({
          "username": username,
          "bio": bio,
          "birthday": birthday,
        }),
      );

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static Future<String?> uploadAvatar(
    int userId,
    File image, {
    String? token,
  }) async {
    try {
      final authToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      var request = http.MultipartRequest(
        'POST',
        Uri.parse("$baseUrl/profile/avatar/$userId"),
      );
      if (authToken.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $authToken';
      }

      request.files.add(
        await http.MultipartFile.fromPath(
          "file",
          image.path,
        ),
      );

      final response = await request.send();

      if (response.statusCode == 200) {
        final body = await response.stream.bytesToString();
        return jsonDecode(body)["avatar_url"];
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> changePassword(
    int userId,
    String currentPassword,
    String newPassword, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.put(
        Uri.parse("$baseUrl/change-password/$userId"),
        headers: headers,
        body: jsonEncode({
          "current_password": currentPassword,
          "new_password": newPassword,
        }),
      );

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  // ===========================================================================
  // DIARY & MEMORY PHOTO GALLERY API
  // ===========================================================================

  static Future<List<dynamic>> getPairMemories(
    int partnerId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.get(
        Uri.parse("$baseUrl/memories/pair/$partnerId"),
        headers: headers,
      );

      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  static Future<Map<String, dynamic>?> createDiaryMemory({
    required int partnerId,
    required String entryDate,
    required String content,
    String? moodEmoji,
    File? photo,
    bool isEncrypted = false,
    String? contentNonce,
    String? photoNonce,
    String? token,
  }) async {
    try {
      final authToken = token ?? (await Session.getToken() ?? '');
      var uri = Uri.parse("$baseUrl/memories/create");
      var request = http.MultipartRequest('POST', uri);

      request.headers['Authorization'] = 'Bearer $authToken';
      request.fields['partner_id'] = partnerId.toString();
      request.fields['entry_date'] = entryDate;
      request.fields['content'] = content;
      request.fields['is_encrypted'] = isEncrypted ? 'true' : 'false';
      if (contentNonce != null && contentNonce.isNotEmpty) {
        request.fields['content_nonce'] = contentNonce;
      }
      if (photoNonce != null && photoNonce.isNotEmpty) {
        request.fields['photo_nonce'] = photoNonce;
      }
      if (moodEmoji != null && moodEmoji.isNotEmpty) {
        request.fields['mood_emoji'] = moodEmoji;
      }

      if (photo != null && await photo.exists()) {
        request.files.add(
          await http.MultipartFile.fromPath('photo', photo.path),
        );
      }

      final streamed = await request.send();
      if (streamed.statusCode == 200) {
        final body = await streamed.stream.bytesToString();
        return jsonDecode(body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> deleteDiaryMemory(
    int memoryId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.delete(
        Uri.parse("$baseUrl/memories/$memoryId"),
        headers: headers,
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  // =========================
  // VOICE & VIDEO CALLING
  // =========================
  static Future<Map<String, dynamic>?> initiateCall(
    int receiverId, {
    String callType = 'voice',
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/call/initiate'),
        headers: headers,
        body: jsonEncode({
          'receiver_id': receiverId,
          'call_type': callType,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> respondToCall(
    int callId,
    String action, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/call/respond'),
        headers: headers,
        body: jsonEncode({
          'call_id': callId,
          'action': action,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> endCall(
    int callId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.post(
        Uri.parse('$baseUrl/call/end'),
        headers: headers,
        body: jsonEncode({
          'call_id': callId,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> getActiveCall(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.get(
        Uri.parse('$baseUrl/call/active/$userId'),
        headers: headers,
      );
      if (response.statusCode == 200 && response.body.isNotEmpty && response.body != 'null') {
        return jsonDecode(response.body);
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<List<dynamic>?> getCallHistory(
    int partnerId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.get(
        Uri.parse('$baseUrl/call/history/$partnerId'),
        headers: headers,
      ).timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as List<dynamic>;
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> deleteCallSession(int callId, {String? token}) async {
    try {
      final headers = await _authHeaders(token: token);
      final response = await http.delete(
        Uri.parse('$baseUrl/call/session/$callId'),
        headers: headers,
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> getTurnCredentials({String? token}) async {
    try {
      final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      if (effectiveToken.isEmpty) return null;
      final response = await http.get(
        Uri.parse('$baseUrl/call/turn-credentials'),
        headers: {'Authorization': 'Bearer $effectiveToken'},
      ).timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Obtains a short-lived (60s) single-use WebSocket ticket for secure signaling auth
  static Future<String?> getCallTicket({String? token}) async {
    try {
      final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      if (effectiveToken.isEmpty) return null;
      final response = await http.post(
        Uri.parse('$baseUrl/call/ticket'),
        headers: {'Authorization': 'Bearer $effectiveToken'},
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return data['ticket'] as String?;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Diagnostic call debug endpoint
  static Future<Map<String, dynamic>?> getCallDebug({String? token}) async {
    try {
      final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      if (effectiveToken.isEmpty) return null;
      final response = await http.get(
        Uri.parse('$baseUrl/call/debug'),
        headers: {'Authorization': 'Bearer $effectiveToken'},
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> registerDevicePushToken(String pushToken, {String platform = "android", String? token}) async {
    try {
      final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      if (effectiveToken.isEmpty) return false;
      final response = await http.post(
        Uri.parse('$baseUrl/call/device-token'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $effectiveToken',
        },
        body: jsonEncode({'token': pushToken, 'platform': platform}),
      ).timeout(const Duration(seconds: 10));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> unregisterDevicePushToken(String pushToken, {String? token}) async {
    try {
      final effectiveToken = (token != null && token.isNotEmpty) ? token : (await Session.getToken() ?? '');
      if (effectiveToken.isEmpty) return false;
      final response = await http.delete(
        Uri.parse('$baseUrl/call/device-token?token=$pushToken'),
        headers: {'Authorization': 'Bearer $effectiveToken'},
      ).timeout(const Duration(seconds: 10));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  // =========================
  // AUTH STATE & HARDWARE BIOMETRIC SIGN-IN
  // =========================

  static Future<Map<String, dynamic>> getPairStatusWithAuthState(
    int userId, {
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await _sendBiometricRequest(
        'GET',
        Uri.parse('$baseUrl/pair-status/$userId'),
        headers: headers,
        timeout: const Duration(milliseconds: 2500),
      );
      if (response.statusCode == 200) {
        return {
          'ok': true,
          'unauthorized': false,
          'data': jsonDecode(response.body),
        };
      }
      if (response.statusCode == 401) {
        return {'ok': false, 'unauthorized': true};
      }
      return {'ok': false, 'unauthorized': false};
    } catch (_) {
      return {'ok': false, 'unauthorized': false};
    }
  }

  static Future<Map<String, dynamic>> reauthenticate({
    String? password,
    String? googleIdToken,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      final body = <String, dynamic>{};
      if (password != null && password.isNotEmpty) body['password'] = password;
      if (googleIdToken != null && googleIdToken.isNotEmpty) {
        body['google_id_token'] = googleIdToken;
      }
      final response = await _sendBiometricRequest(
        'POST',
        Uri.parse('$baseUrl/auth/reauthenticate'),
        headers: headers,
        body: jsonEncode(body),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return {
        'error': _safeDetailFromResponse(
          response,
          'Reauthentication failed (${response.statusCode}).',
        ),
        'status_code': response.statusCode,
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<Map<String, dynamic>?> biometricEnrollChallenge({
    required String deviceId,
    required String deviceName,
    required String platform,
    String? reauthToken,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      if (reauthToken != null && reauthToken.isNotEmpty) {
        headers['X-Reauth-Token'] = reauthToken;
      }
      final response = await _sendBiometricRequest(
        'POST',
        Uri.parse('$baseUrl/auth/biometric/enroll/challenge'),
        headers: headers,
        body: jsonEncode({
          'device_id': deviceId,
          'device_name': deviceName,
          'platform': platform,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      final detail = _safeDetailFromResponse(
        response,
        'Unable to start biometric enrollment (${response.statusCode}).',
      );
      return {
        'error': detail,
        'status_code': response.statusCode,
        if (response.statusCode == 403 &&
            detail.toLowerCase().contains('recent full authentication'))
          'error_code': 'reauth_required',
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<Map<String, dynamic>?> biometricEnrollVerify({
    required String challengeId,
    required String credentialId,
    required String publicKeySpki,
    required String signature,
    List<String> attestationChain = const [],
    String? reauthToken,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token);
      if (reauthToken != null && reauthToken.isNotEmpty) {
        headers['X-Reauth-Token'] = reauthToken;
      }
      final response = await _sendBiometricRequest(
        'POST',
        Uri.parse('$baseUrl/auth/biometric/enroll/verify'),
        headers: headers,
        body: jsonEncode({
          'challenge_id': challengeId,
          'credential_id': credentialId,
          'public_key_spki': publicKeySpki,
          'signature': signature,
          'attestation_chain': attestationChain,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return {
        'error': _safeDetailFromResponse(
          response,
          'Biometric enrollment verification failed (${response.statusCode}).',
        ),
        'status_code': response.statusCode,
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<Map<String, dynamic>?> biometricChallenge({
    required String credentialId,
    required int userId,
  }) async {
    try {
      final response = await _sendBiometricRequest(
        'POST',
        Uri.parse('$baseUrl/auth/biometric/challenge'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'credential_id': credentialId,
          'user_id': userId,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return {
        'error': _safeDetailFromResponse(
          response,
          'Biometric sign-in challenge failed (${response.statusCode}).',
        ),
        'status_code': response.statusCode,
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<Map<String, dynamic>?> biometricVerify({
    required String challengeId,
    required String credentialId,
    required int userId,
    required String signature,
  }) async {
    try {
      final response = await _sendBiometricRequest(
        'POST',
        Uri.parse('$baseUrl/auth/biometric/verify'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'challenge_id': challengeId,
          'credential_id': credentialId,
          'user_id': userId,
          'signature': signature,
        }),
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      return {
        'error': _safeDetailFromResponse(
          response,
          'Biometric verification failed (${response.statusCode}).',
        ),
        'status_code': response.statusCode,
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<List<Map<String, dynamic>>?> getBiometricCredentials({
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      final response = await _sendBiometricRequest(
        'GET',
        Uri.parse('$baseUrl/auth/biometric/credentials'),
        headers: headers,
      );
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> revokeBiometricCredential({
    required String credentialId,
    String? reauthToken,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      if (reauthToken != null && reauthToken.isNotEmpty) {
        headers['X-Reauth-Token'] = reauthToken;
      }
      final response = await _sendBiometricRequest(
        'DELETE',
        Uri.parse('$baseUrl/auth/biometric/credentials/$credentialId'),
        headers: headers,
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      final detail = _safeDetailFromResponse(
        response,
        'Failed to revoke device (${response.statusCode}).',
      );
      return {
        'error': detail,
        'status_code': response.statusCode,
        if (response.statusCode == 403 &&
            detail.toLowerCase().contains('recent full authentication'))
          'error_code': 'reauth_required',
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }

  static Future<Map<String, dynamic>> revokeAllBiometricCredentials({
    String? reauthToken,
    String? token,
  }) async {
    try {
      final headers = await _authHeaders(token: token, json: false);
      if (reauthToken != null && reauthToken.isNotEmpty) {
        headers['X-Reauth-Token'] = reauthToken;
      }
      final response = await _sendBiometricRequest(
        'DELETE',
        Uri.parse('$baseUrl/auth/biometric/credentials'),
        headers: headers,
      );
      if (response.statusCode == 200) {
        return jsonDecode(response.body) as Map<String, dynamic>;
      }
      final detail = _safeDetailFromResponse(
        response,
        'Failed to revoke credentials (${response.statusCode}).',
      );
      return {
        'error': detail,
        'status_code': response.statusCode,
        if (response.statusCode == 403 &&
            detail.toLowerCase().contains('recent full authentication'))
          'error_code': 'reauth_required',
      };
    } catch (_) {
      return {
        'error': 'Cannot connect to server. Please check your connection.',
        'network_error': true,
      };
    }
  }
}
