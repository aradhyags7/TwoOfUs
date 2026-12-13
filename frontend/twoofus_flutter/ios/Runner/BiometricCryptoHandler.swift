import Flutter
import Foundation
import LocalAuthentication
import Security

/// Native iOS Secure Enclave ECDSA P-256 handler for TwoOfUs biometric sign-in.
///
/// Guarantees:
/// - Keys live exclusively in the Secure Enclave (`kSecAttrTokenIDSecureEnclave`) and cannot be exported.
/// - `biometryCurrentSet` + `privateKeyUsage` with `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`
///   binds signatures to enrolled biometrics only (no passcode fallback) and invalidates keys if Face ID/Touch ID changes.
/// - A fresh `LAContext` with `touchIDAuthenticationAllowableReuseDuration = 0` is created per call so
///   authentication contexts are never reused across independent sign-in attempts.
/// - Note: Unlike Android Key Attestation, iOS does not provide a Google-verifiable certificate chain on
///   custom `SecKey` entries without `DCAppAttestService`; callers must document this trust boundary.
final class BiometricCryptoHandler {
  static let channelName = "com.twoofus/biometric_crypto"

  // ASN.1 SPKI prefix for uncompressed ECDSA P-256 (secp256r1 / prime256v1) keys.
  private static let ecP256SpkiPrefix = Data([
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86,
    0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a,
    0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
    0x42, 0x00,
  ])

  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "getCapabilities":
        result(getCapabilities())
      case "hasKey":
        guard let args = call.arguments as? [String: Any],
              let alias = args["alias"] as? String, !alias.isEmpty else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing key alias.", details: nil))
          return
        }
        result(getKeyStatus(alias: alias) == "valid")
      case "getKeyStatus":
        guard let args = call.arguments as? [String: Any],
              let alias = args["alias"] as? String, !alias.isEmpty else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing key alias.", details: nil))
          return
        }
        result(getKeyStatus(alias: alias))
      case "deleteKey":
        guard let args = call.arguments as? [String: Any],
              let alias = args["alias"] as? String, !alias.isEmpty else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing key alias.", details: nil))
          return
        }
        deleteKey(alias: alias)
        result(true)
      case "generateAndSignEnrollmentKey":
        guard let args = call.arguments as? [String: Any],
              let alias = args["alias"] as? String, !alias.isEmpty,
              let challengePayload = args["challengePayload"] as? String, !challengePayload.isEmpty else {
          result(FlutterError(code: "INVALID_ARGS", message: "alias and challengePayload are required.", details: nil))
          return
        }
        let subtitle = (args["subtitle"] as? String) ?? "Confirm Face ID or Touch ID to enroll this device"
        generateAndSignEnrollmentKey(
          alias: alias,
          challengePayload: challengePayload,
          localizedReason: subtitle,
          result: result
        )
      case "signChallenge":
        guard let args = call.arguments as? [String: Any],
              let alias = args["alias"] as? String, !alias.isEmpty,
              let challengePayload = args["challengePayload"] as? String, !challengePayload.isEmpty else {
          result(FlutterError(code: "INVALID_ARGS", message: "alias and challengePayload are required.", details: nil))
          return
        }
        let subtitle = (args["subtitle"] as? String) ?? "Verify Face ID or Touch ID to sign in"
        signChallenge(
          alias: alias,
          challengePayload: challengePayload,
          localizedReason: subtitle,
          result: result
        )
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func freshAuthContext() -> LAContext {
    let context = LAContext()
    // Explicitly prevent OS reuse of prior Touch ID / Face ID authentication across operations.
    context.touchIDAuthenticationAllowableReuseDuration = 0
    context.localizedFallbackTitle = ""
    return context
  }

  private static func getCapabilities() -> [String: Any] {
    let context = freshAuthContext()
    var authError: NSError?
    let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError)

    #if targetEnvironment(simulator)
    // iOS Simulator lacks physical Secure Enclave hardware for custom biometric keys.
    let secureEnclaveSupported = false
    #else
    let secureEnclaveSupported = canEvaluate
    #endif

    let status: String
    if canEvaluate && secureEnclaveSupported {
      status = "available"
    } else if !secureEnclaveSupported {
      status = "unsupported"
    } else if let laErr = authError as? LAError {
      switch laErr.code {
      case .biometryNotEnrolled:
        status = "none_enrolled"
      case .biometryLockout:
        status = "hardware_unavailable"
      case .biometryNotAvailable, .passcodeNotSet:
        status = "no_hardware"
      default:
        status = "unsupported"
      }
    } else {
      status = "unsupported"
    }

    return [
      "supported": canEvaluate && secureEnclaveSupported,
      "status": status,
      "supportsAttestation": false,
      "platform": "ios",
    ]
  }

  private static func tagData(for alias: String) -> Data {
    return Data("com.twoofus.biometric.\(alias)".utf8)
  }

  private static func loadPrivateKey(alias: String, context: LAContext? = nil) -> SecKey? {
    var query: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrApplicationTag as String: tagData(for: alias),
      kSecReturnRef as String: true,
    ]
    if let ctx = context {
      query[kSecUseAuthenticationContext as String] = ctx
    }
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let item = item else {
      return nil
    }
    return (item as! SecKey)
  }

  private static func getKeyStatus(alias: String) -> String {
    let ctx = freshAuthContext()
    ctx.interactionNotAllowed = true
    return loadPrivateKey(alias: alias, context: ctx) != nil ? "valid" : "missing"
  }

  private static func deleteKey(alias: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrApplicationTag as String: tagData(for: alias),
    ]
    SecItemDelete(query as CFDictionary)
  }

  private static func exportSpkiBase64(from privateKey: SecKey) -> String? {
    guard let publicKey = SecKeyCopyPublicKey(privateKey) else { return nil }
    var cfErr: Unmanaged<CFError>?
    guard let rawPoint = SecKeyCopyExternalRepresentation(publicKey, &cfErr) as Data? else {
      return nil
    }
    guard rawPoint.count == 65, rawPoint.first == 0x04 else {
      return nil
    }
    var spki = Data()
    spki.append(ecP256SpkiPrefix)
    spki.append(rawPoint)
    return spki.base64EncodedString()
  }

  private static func generateAndSignEnrollmentKey(
    alias: String,
    challengePayload: String,
    localizedReason: String,
    result: @escaping FlutterResult
  ) {
    let capabilityCtx = freshAuthContext()
    var capError: NSError?
    guard capabilityCtx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &capError) else {
      result(mapLaError(capError))
      return
    }

    var accessErr: Unmanaged<CFError>?
    guard let accessControl = SecAccessControlCreateWithFlags(
      kCFAllocatorDefault,
      kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
      [.privateKeyUsage, .biometryCurrentSet],
      &accessErr
    ) else {
      result(FlutterError(code: "UNSUPPORTED_HARDWARE", message: "Secure Enclave access control unavailable.", details: nil))
      return
    }

    deleteKey(alias: alias)

    let tag = tagData(for: alias)
    let attributes: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
      kSecPrivateKeyAttrs as String: [
        kSecAttrIsPermanent as String: true,
        kSecAttrApplicationTag as String: tag,
        kSecAttrAccessControl as String: accessControl,
      ],
    ]

    var createErr: Unmanaged<CFError>?
    guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &createErr) else {
      result(FlutterError(
        code: "HARDWARE_BACKED_REQUIRED",
        message: "Secure Enclave key generation failed on this device.",
        details: createErr?.takeRetainedValue().localizedDescription
      ))
      return
    }

    guard let spkiB64 = exportSpkiBase64(from: privateKey) else {
      deleteKey(alias: alias)
      result(FlutterError(code: "KEY_GENERATION_FAILED", message: "Failed to export public key SPKI.", details: nil))
      return
    }

    evaluateAndSign(
      alias: alias,
      privateKey: privateKey,
      challengePayload: challengePayload,
      localizedReason: localizedReason,
      onSuccess: { signatureB64 in
        result([
          "publicKeySpki": spkiB64,
          "signature": signatureB64,
          "attestationChain": [String](),
        ])
      },
      onFailure: { flutterErr in
        deleteKey(alias: alias)
        result(flutterErr)
      }
    )
  }

  private static func signChallenge(
    alias: String,
    challengePayload: String,
    localizedReason: String,
    result: @escaping FlutterResult
  ) {
    let lookupCtx = freshAuthContext()
    lookupCtx.interactionNotAllowed = true
    guard let privateKey = loadPrivateKey(alias: alias, context: lookupCtx) else {
      result(FlutterError(
        code: "KEY_NOT_FOUND",
        message: "No Secure Enclave biometric key found for this account on this device.",
        details: nil
      ))
      return
    }

    evaluateAndSign(
      alias: alias,
      privateKey: privateKey,
      challengePayload: challengePayload,
      localizedReason: localizedReason,
      onSuccess: { signatureB64 in
        result(["signature": signatureB64])
      },
      onFailure: { flutterErr in
        result(flutterErr)
      }
    )
  }

  private static func evaluateAndSign(
    alias: String,
    privateKey _: SecKey,
    challengePayload: String,
    localizedReason: String,
    onSuccess: @escaping (String) -> Void,
    onFailure: @escaping (FlutterError) -> Void
  ) {
    let authCtx = freshAuthContext()
    authCtx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: localizedReason) { success, err in
      DispatchQueue.main.async {
        if !success {
          onFailure(mapLaError(err as NSError?))
          return
        }

        // Re-fetch key ref bound directly to this freshly evaluated LAContext.
        guard let boundKey = loadPrivateKey(alias: alias, context: authCtx) else {
          onFailure(FlutterError(
            code: "KEY_INVALIDATED",
            message: "Biometric enrollment changed and invalidated this device key.",
            details: nil
          ))
          return
        }

        let payloadData = Data(challengePayload.utf8) as CFData
        var signErr: Unmanaged<CFError>?
        guard let sigData = SecKeyCreateSignature(
          boundKey,
          .ecdsaSignatureMessageX962SHA256,
          payloadData,
          &signErr
        ) as Data? else {
          let cfMsg = signErr?.takeRetainedValue().localizedDescription ?? "Unknown signing error"
          onFailure(FlutterError(code: "SIGNING_FAILED", message: cfMsg, details: nil))
          return
        }
        onSuccess(sigData.base64EncodedString())
      }
    }
  }

  private static func mapLaError(_ error: NSError?) -> FlutterError {
    guard let laErr = error as? LAError else {
      return FlutterError(
        code: "BIOMETRIC_AUTH_FAILED",
        message: error?.localizedDescription ?? "Biometric authentication failed.",
        details: nil
      )
    }
    switch laErr.code {
    case .userCancel, .appCancel, .systemCancel, .userFallback:
      return FlutterError(code: "BIOMETRIC_CANCELLED", message: "Biometric verification was cancelled.", details: nil)
    case .biometryLockout:
      return FlutterError(code: "BIOMETRIC_LOCKOUT", message: "Biometrics locked due to failed attempts.", details: nil)
    case .biometryNotEnrolled:
      return FlutterError(code: "NO_BIOMETRICS_ENROLLED", message: "No Face ID or Touch ID is enrolled.", details: nil)
    case .biometryNotAvailable, .passcodeNotSet:
      return FlutterError(code: "UNSUPPORTED_HARDWARE", message: "Biometrics or device passcode not configured.", details: nil)
    default:
      return FlutterError(code: "BIOMETRIC_AUTH_FAILED", message: laErr.localizedDescription, details: nil)
    }
  }
}
