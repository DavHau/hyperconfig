package com.davhau.voiceunlock

import android.content.pm.PackageManager
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec

/**
 * The two Keystore keys:
 *  - "approve": EC P-256 signing key. Every use needs a fresh strong
 *    biometric (timeout 0), it is invalidated when a fingerprint is added
 *    or removed, StrongBox (the Titan M2 on Pixels) when present. Its
 *    attestation chain, with the gateway's challenge, goes to the gateway
 *    at pairing.
 *  - "push": EC P-256 key agreement key for the UnifiedPush payload
 *    encryption (RFC 8291); no user auth (messages arrive locked).
 */
object Keys {
    private const val APPROVE = "approve"
    private const val PUSH = "push"
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    fun hasApproveKey(): Boolean = ks().containsAlias(APPROVE)

    fun deleteApproveKey() {
        ks().deleteEntry(APPROVE)
    }

    /** New approve key; returns (SPKI DER, attestation chain DER list, strongbox?). */
    fun newApproveKey(ctx: Context, challenge: ByteArray): Triple<ByteArray, List<ByteArray>, Boolean> {
        deleteApproveKey()
        val strongBox = ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        fun gen(sb: Boolean) {
            val spec = KeyGenParameterSpec.Builder(APPROVE, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setUserAuthenticationRequired(true)
                .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
                .setInvalidatedByBiometricEnrollment(true)
                .setAttestationChallenge(challenge)
                .setIsStrongBoxBacked(sb)
                .build()
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(spec)
                generateKeyPair()
            }
        }
        var usedStrongBox = strongBox
        try {
            gen(strongBox)
        } catch (e: StrongBoxUnavailableException) {
            usedStrongBox = false
            gen(false)
        }
        val chain = ks().getCertificateChain(APPROVE).map { it.encoded }
        val spki = ks().getCertificate(APPROVE).publicKey.encoded
        return Triple(spki, chain, usedStrongBox)
    }

    /** A Signature ready for BiometricPrompt's CryptoObject (null: key gone/invalidated). */
    fun approveSignature(): Signature? = try {
        val key = ks().getKey(APPROVE, null) as? PrivateKey ?: return null
        Signature.getInstance("SHA256withECDSA").apply { initSign(key) }
    } catch (e: android.security.keystore.KeyPermanentlyInvalidatedException) {
        null
    }

    fun pushKey(): Pair<PrivateKey, ECPublicKey> {
        val k = ks()
        if (!k.containsAlias(PUSH)) {
            val spec = KeyGenParameterSpec.Builder(PUSH, KeyProperties.PURPOSE_AGREE_KEY)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .build()
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(spec)
                generateKeyPair()
            }
        }
        val priv = k.getKey(PUSH, null) as PrivateKey
        val pub = k.getCertificate(PUSH).publicKey as ECPublicKey
        return priv to pub
    }
}
