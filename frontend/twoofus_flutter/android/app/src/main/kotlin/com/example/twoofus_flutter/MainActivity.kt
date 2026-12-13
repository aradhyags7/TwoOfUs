package com.example.twoofus_flutter

import android.content.pm.PackageManager
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.Base64
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.ProviderException
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val SECURITY_CHANNEL = "com.twoofus/security"
        private const val BIOMETRIC_CRYPTO_CHANNEL = "com.twoofus/biometric_crypto"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SECURITY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "enableSecureScreen" -> {
                        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        result.success(true)
                    }
                    "disableSecureScreen" -> {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BIOMETRIC_CRYPTO_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getCapabilities" -> result.success(getBiometricCapabilities())
                    "hasKey" -> {
                        val alias = call.argument<String>("alias")
                        if (alias.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing key alias.", null)
                        } else {
                            result.success(getKeyStatusInternal(alias) == "valid")
                        }
                    }
                    "getKeyStatus" -> {
                        val alias = call.argument<String>("alias")
                        if (alias.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing key alias.", null)
                        } else {
                            result.success(getKeyStatusInternal(alias))
                        }
                    }
                    "deleteKey" -> {
                        val alias = call.argument<String>("alias")
                        if (alias.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing key alias.", null)
                        } else {
                            deleteAliasQuietly(alias)
                            result.success(true)
                        }
                    }
                    "generateAndSignEnrollmentKey" -> {
                        val alias = call.argument<String>("alias")
                        val attestationChallengeB64 = call.argument<String>("attestationChallengeB64")
                        val challengePayload = call.argument<String>("challengePayload")
                        val title = call.argument<String>("title") ?: "Enable Biometric Sign-In"
                        val subtitle = call.argument<String>("subtitle")
                            ?: "Verify your biometrics to bind this device key"
                        if (alias.isNullOrBlank() ||
                            attestationChallengeB64.isNullOrBlank() ||
                            challengePayload.isNullOrBlank()
                        ) {
                            result.error(
                                "INVALID_ARGS",
                                "alias, attestationChallengeB64, and challengePayload are required.",
                                null
                            )
                        } else {
                            handleGenerateAndSignEnrollmentKey(
                                alias = alias,
                                attestationChallengeB64 = attestationChallengeB64,
                                challengePayload = challengePayload,
                                title = title,
                                subtitle = subtitle,
                                result = result,
                            )
                        }
                    }
                    "signChallenge" -> {
                        val alias = call.argument<String>("alias")
                        val challengePayload = call.argument<String>("challengePayload")
                        val title = call.argument<String>("title") ?: "Sign In to TwoOfUs"
                        val subtitle = call.argument<String>("subtitle")
                            ?: "Confirm with your biometric sensor"
                        if (alias.isNullOrBlank() || challengePayload.isNullOrBlank()) {
                            result.error(
                                "INVALID_ARGS",
                                "alias and challengePayload are required.",
                                null
                            )
                        } else {
                            handleSignChallenge(
                                alias = alias,
                                challengePayload = challengePayload,
                                title = title,
                                subtitle = subtitle,
                                result = result,
                            )
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun getBiometricCapabilities(): Map<String, Any> {
        val biometricManager = BiometricManager.from(this)
        val authStatus = biometricManager.canAuthenticate(
            BiometricManager.Authenticators.BIOMETRIC_STRONG
        )
        val statusCode = when (authStatus) {
            BiometricManager.BIOMETRIC_SUCCESS -> "available"
            BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE -> "no_hardware"
            BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE -> "hardware_unavailable"
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "none_enrolled"
            BiometricManager.BIOMETRIC_ERROR_SECURITY_UPDATE_REQUIRED -> "security_update_required"
            else -> "unsupported"
        }
        val apiSupported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.N
        val supportsStrongBox = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        return mapOf(
            "supported" to (authStatus == BiometricManager.BIOMETRIC_SUCCESS && apiSupported),
            "status" to if (apiSupported) statusCode else "unsupported",
            "apiLevel" to Build.VERSION.SDK_INT,
            "supportsStrongBox" to supportsStrongBox,
            "supportsAttestation" to apiSupported,
            "platform" to "android",
        )
    }

    private fun getKeyStore(): KeyStore {
        return KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
    }

    private fun isKeyHardwareBacked(privateKey: PrivateKey): Boolean {
        val factory = KeyFactory.getInstance(privateKey.algorithm, ANDROID_KEYSTORE)
        val keyInfo = factory.getKeySpec(privateKey, KeyInfo::class.java)
        if (!keyInfo.isUserAuthenticationRequired) {
            return false
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            keyInfo.securityLevel == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT ||
                keyInfo.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX
        } else {
            @Suppress("DEPRECATION")
            keyInfo.isInsideSecureHardware
        }
    }

    private fun getKeyStatusInternal(alias: String): String {
        return try {
            val ks = getKeyStore()
            if (!ks.containsAlias(alias)) {
                return "missing"
            }
            val privateKey = ks.getKey(alias, null) as? PrivateKey ?: return "missing"
            if (!isKeyHardwareBacked(privateKey)) {
                return "unsupported_software"
            }
            val signature = Signature.getInstance("SHA256withECDSA")
            signature.initSign(privateKey)
            "valid"
        } catch (_: KeyPermanentlyInvalidatedException) {
            "invalidated"
        } catch (_: Exception) {
            "invalidated"
        }
    }

    private fun deleteAliasQuietly(alias: String) {
        try {
            val ks = getKeyStore()
            if (ks.containsAlias(alias)) {
                ks.deleteEntry(alias)
            }
        } catch (_: Exception) {
        }
    }

    private fun handleGenerateAndSignEnrollmentKey(
        alias: String,
        attestationChallengeB64: String,
        challengePayload: String,
        title: String,
        subtitle: String,
        result: MethodChannel.Result,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            result.error(
                "UNSUPPORTED_HARDWARE",
                "Android 7.0+ (API 24+) is required for biometric invalidation and key attestation.",
                null
            )
            return
        }

        val biometricStatus = BiometricManager.from(this).canAuthenticate(
            BiometricManager.Authenticators.BIOMETRIC_STRONG
        )
        if (biometricStatus != BiometricManager.BIOMETRIC_SUCCESS) {
            reportBiometricManagerFailure(biometricStatus, result)
            return
        }

        val attestationChallenge = try {
            Base64.decode(attestationChallengeB64, Base64.DEFAULT)
        } catch (_: IllegalArgumentException) {
            result.error("INVALID_ARGS", "Malformed attestation challenge.", null)
            return
        }
        if (attestationChallenge.isEmpty()) {
            result.error("INVALID_ARGS", "Empty attestation challenge.", null)
            return
        }

        deleteAliasQuietly(alias)

        val keyPair: KeyPair = try {
            generateHardwareEcKeyPair(alias, attestationChallenge)
        } catch (e: SecurityException) {
            deleteAliasQuietly(alias)
            result.error(
                "HARDWARE_BACKED_REQUIRED",
                e.message ?: "Hardware-backed Keystore is unavailable on this device.",
                null
            )
            return
        } catch (e: Exception) {
            deleteAliasQuietly(alias)
            result.error(
                "KEY_GENERATION_FAILED",
                "Failed to initialize hardware biometric key.",
                e.message
            )
            return
        }

        val publicKeySpki = Base64.encodeToString(keyPair.public.encoded, Base64.NO_WRAP)
        val attestationChain = try {
            val ks = getKeyStore()
            ks.getCertificateChain(alias)?.map { cert ->
                Base64.encodeToString(cert.encoded, Base64.NO_WRAP)
            } ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }

        val signature = try {
            Signature.getInstance("SHA256withECDSA").apply {
                initSign(keyPair.private)
            }
        } catch (e: Exception) {
            deleteAliasQuietly(alias)
            result.error("CRYPTO_INIT_FAILED", "Failed to initialize biometric signature.", e.message)
            return
        }

        authenticateAndSign(
            signature = signature,
            challengePayload = challengePayload,
            title = title,
            subtitle = subtitle,
            onSuccess = { sigB64 ->
                result.success(
                    mapOf(
                        "publicKeySpki" to publicKeySpki,
                        "signature" to sigB64,
                        "attestationChain" to attestationChain,
                    )
                )
            },
            onFailure = { code, msg ->
                deleteAliasQuietly(alias)
                result.error(code, msg, null)
            }
        )
    }

    private fun generateHardwareEcKeyPair(alias: String, attestationChallenge: ByteArray): KeyPair {
        val generator = KeyPairGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_EC,
            ANDROID_KEYSTORE
        )

        fun buildSpec(useStrongBox: Boolean): KeyGenParameterSpec {
            val builder = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setUserAuthenticationRequired(true)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
            } else {
                @Suppress("DEPRECATION")
                builder.setUserAuthenticationValidityDurationSeconds(-1)
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                builder.setInvalidatedByBiometricEnrollment(true)
                builder.setAttestationChallenge(attestationChallenge)
            }

            if (useStrongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                builder.setIsStrongBoxBacked(true)
            }
            return builder.build()
        }

        val keyPair = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                generator.initialize(buildSpec(useStrongBox = true))
                generator.generateKeyPair()
            } catch (e: Exception) {
                val isStrongBoxUnavailable = e is StrongBoxUnavailableException ||
                    (e is ProviderException &&
                        (e.message?.contains("StrongBox", ignoreCase = true) == true ||
                            e.cause is StrongBoxUnavailableException))
                if (!isStrongBoxUnavailable) {
                    throw e
                }
                generator.initialize(buildSpec(useStrongBox = false))
                generator.generateKeyPair()
            }
        } else {
            generator.initialize(buildSpec(useStrongBox = false))
            generator.generateKeyPair()
        }

        if (!isKeyHardwareBacked(keyPair.private)) {
            deleteAliasQuietly(alias)
            throw SecurityException("Device does not support hardware-backed biometric keys.")
        }
        return keyPair
    }

    private fun handleSignChallenge(
        alias: String,
        challengePayload: String,
        title: String,
        subtitle: String,
        result: MethodChannel.Result,
    ) {
        val biometricStatus = BiometricManager.from(this).canAuthenticate(
            BiometricManager.Authenticators.BIOMETRIC_STRONG
        )
        if (biometricStatus != BiometricManager.BIOMETRIC_SUCCESS) {
            reportBiometricManagerFailure(biometricStatus, result)
            return
        }

        val ks = try {
            getKeyStore()
        } catch (e: Exception) {
            result.error("KEYSTORE_ERROR", "Unable to open Android Keystore.", e.message)
            return
        }

        if (!ks.containsAlias(alias)) {
            result.error("KEY_NOT_FOUND", "No enrolled biometric key found for this account on this device.", null)
            return
        }

        val privateKey = try {
            ks.getKey(alias, null) as? PrivateKey
        } catch (_: Exception) {
            null
        }
        if (privateKey == null) {
            result.error("KEY_NOT_FOUND", "Biometric private key is missing.", null)
            return
        }

        if (!isKeyHardwareBacked(privateKey)) {
            result.error(
                "HARDWARE_BACKED_REQUIRED",
                "Stored biometric key is not hardware-backed.",
                null
            )
            return
        }

        val signature = try {
            Signature.getInstance("SHA256withECDSA").apply {
                initSign(privateKey)
            }
        } catch (_: KeyPermanentlyInvalidatedException) {
            result.error(
                "KEY_INVALIDATED",
                "Device biometric enrollment changed. Please sign in with your password and re-enroll.",
                null
            )
            return
        } catch (e: Exception) {
            result.error("CRYPTO_INIT_FAILED", "Failed to initialize biometric signature.", e.message)
            return
        }

        authenticateAndSign(
            signature = signature,
            challengePayload = challengePayload,
            title = title,
            subtitle = subtitle,
            onSuccess = { sigB64 ->
                result.success(mapOf("signature" to sigB64))
            },
            onFailure = { code, msg ->
                result.error(code, msg, null)
            }
        )
    }

    private fun authenticateAndSign(
        signature: Signature,
        challengePayload: String,
        title: String,
        subtitle: String,
        onSuccess: (String) -> Unit,
        onFailure: (String, String) -> Unit,
    ) {
        val completed = AtomicBoolean(false)
        runOnUiThread {
            try {
                val executor = ContextCompat.getMainExecutor(this)
                val prompt = BiometricPrompt(
                    this,
                    executor,
                    object : BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(
                            authResult: BiometricPrompt.AuthenticationResult
                        ) {
                            if (!completed.compareAndSet(false, true)) return
                            val unlockedSig = authResult.cryptoObject?.signature
                            if (unlockedSig == null) {
                                onFailure(
                                    "CRYPTO_OBJECT_MISSING",
                                    "OS did not return an unlocked cryptographic signature."
                                )
                                return
                            }
                            try {
                                unlockedSig.update(challengePayload.toByteArray(StandardCharsets.UTF_8))
                                val rawSig = unlockedSig.sign()
                                onSuccess(Base64.encodeToString(rawSig, Base64.NO_WRAP))
                            } catch (_: KeyPermanentlyInvalidatedException) {
                                onFailure(
                                    "KEY_INVALIDATED",
                                    "Device biometrics changed. Please sign in with your password and re-enroll."
                                )
                            } catch (e: Exception) {
                                onFailure(
                                    "SIGNING_FAILED",
                                    "Hardware biometric signing failed: ${e.message ?: "unknown error"}"
                                )
                            }
                        }

                        override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                            if (!completed.compareAndSet(false, true)) return
                            val (mappedCode, mappedMsg) = when (errorCode) {
                                BiometricPrompt.ERROR_USER_CANCELED,
                                BiometricPrompt.ERROR_NEGATIVE_BUTTON,
                                BiometricPrompt.ERROR_CANCELED ->
                                    "BIOMETRIC_CANCELLED" to "Biometric verification was cancelled."
                                BiometricPrompt.ERROR_LOCKOUT ->
                                    "BIOMETRIC_LOCKOUT" to "Too many attempts. Biometrics temporarily locked; try again shortly or use your password."
                                BiometricPrompt.ERROR_LOCKOUT_PERMANENT ->
                                    "BIOMETRIC_LOCKOUT_PERMANENT" to "Biometrics locked due to repeated failures. Unlock your device or sign in with your password."
                                BiometricPrompt.ERROR_NO_BIOMETRICS ->
                                    "NO_BIOMETRICS_ENROLLED" to "No biometrics are enrolled on this device."
                                BiometricPrompt.ERROR_HW_NOT_PRESENT,
                                BiometricPrompt.ERROR_HW_UNAVAILABLE ->
                                    "UNSUPPORTED_HARDWARE" to "Strong biometric hardware is currently unavailable."
                                else ->
                                    "BIOMETRIC_AUTH_FAILED" to errString.toString()
                            }
                            onFailure(mappedCode, mappedMsg)
                        }
                    }
                )

                val promptInfo = BiometricPrompt.PromptInfo.Builder()
                    .setTitle(title)
                    .setSubtitle(subtitle)
                    .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
                    .setNegativeButtonText("Cancel")
                    .setConfirmationRequired(false)
                    .build()

                prompt.authenticate(promptInfo, BiometricPrompt.CryptoObject(signature))
            } catch (e: Exception) {
                if (completed.compareAndSet(false, true)) {
                    onFailure("BIOMETRIC_AUTH_FAILED", "Could not start biometric prompt: ${e.message}")
                }
            }
        }
    }

    private fun reportBiometricManagerFailure(status: Int, result: MethodChannel.Result) {
        when (status) {
            BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE -> result.error(
                "UNSUPPORTED_HARDWARE",
                "This device lacks Class 3 (BIOMETRIC_STRONG) biometric hardware.",
                null
            )
            BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE -> result.error(
                "BIOMETRIC_UNAVAILABLE",
                "Biometric hardware is currently unavailable.",
                null
            )
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> result.error(
                "NO_BIOMETRICS_ENROLLED",
                "No strong biometrics are enrolled in device settings.",
                null
            )
            BiometricManager.BIOMETRIC_ERROR_SECURITY_UPDATE_REQUIRED -> result.error(
                "SECURITY_UPDATE_REQUIRED",
                "A system security update is required before biometrics can be used.",
                null
            )
            else -> result.error(
                "BIOMETRIC_UNAVAILABLE",
                "Biometric authentication is not supported on this device.",
                null
            )
        }
    }
}
