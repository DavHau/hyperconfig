package com.davhau.voiceunlock

import java.math.BigInteger
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * The wire format shared with the gateway (modules/nixos/voice-gateway/
 * unlock.py). Plain JVM code: the protocol test runs it against the
 * gateway's Python implementation (protocol-test/).
 */
object Protocol {
    const val APPROVE_PREFIX = "voice-unlock-approve-v1"
    const val PAIR_PREFIX = "voice-unlock-pair-v1"
    const val ENDPOINT_PREFIX = "voice-unlock-endpoint-v1"

    fun b64u(data: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(data)

    fun unb64u(s: String): ByteArray = Base64.getUrlDecoder().decode(s.trim().trimEnd('='))

    private fun lines(vararg parts: String): ByteArray {
        require(parts.none { it.contains('\n') }) { "newline in a signed field" }
        return parts.joinToString("\n").toByteArray(Charsets.UTF_8)
    }

    /** What the phone signs to approve request [rid]: every field it binds. */
    fun approvalMessage(rid: String, nonce: String, device: String, expires: Long, keyId: String): ByteArray =
        lines(APPROVE_PREFIX, rid, nonce, device, expires.toString(), keyId)

    /** Covers the push subscription too (empty strings without one). */
    fun pairMessage(pid: String, challenge: String, spki: String, endpoint: String, p256dh: String, auth: String): ByteArray =
        lines(PAIR_PREFIX, pid, challenge, spki, endpoint, p256dh, auth)

    fun endpointMessage(keyId: String, endpoint: String, p256dh: String, auth: String, ts: Long): ByteArray =
        lines(ENDPOINT_PREFIX, keyId, endpoint, p256dh, auth, ts.toString())

    fun keyId(spki: ByteArray): String = b64u(MessageDigest.getInstance("SHA-256").digest(spki).copyOf(16))

    /** XXXX-XXXX-XXXX, the same as the gateway's pairing page. */
    fun fingerprint(spki: ByteArray): String {
        val hex = MessageDigest.getInstance("SHA-256").digest(spki).joinToString("") { "%02X".format(it) }
        return hex.substring(0, 12).chunked(4).joinToString("-")
    }

    /** Uncompressed X9.62 point of a P-256 public key (the push p256dh). */
    fun uncompressed(key: ECPublicKey): ByteArray {
        fun fixed(v: BigInteger): ByteArray {
            val b = v.toByteArray()
            return when {
                b.size == 32 -> b
                b.size > 32 -> b.copyOfRange(b.size - 32, b.size)
                else -> ByteArray(32 - b.size) + b
            }
        }
        return byteArrayOf(4) + fixed(key.w.affineX) + fixed(key.w.affineY)
    }

    fun publicFromUncompressed(point: ByteArray, like: ECPublicKey): ECPublicKey {
        require(point.size == 65 && point[0].toInt() == 4) { "not an uncompressed P-256 point" }
        val x = BigInteger(1, point.copyOfRange(1, 33))
        val y = BigInteger(1, point.copyOfRange(33, 65))
        val spec = ECPublicKeySpec(ECPoint(x, y), like.params)
        return KeyFactory.getInstance("EC").generatePublic(spec) as ECPublicKey
    }

    private fun hkdf(salt: ByteArray, ikm: ByteArray, info: ByteArray, len: Int): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = mac.doFinal(ikm)
        mac.init(SecretKeySpec(prk, "HmacSHA256"))
        return mac.doFinal(info + byteArrayOf(1)).copyOf(len)
    }

    /** RFC 8291 / RFC 8188 (aes128gcm, one record) decryption of a push. */
    fun webPushDecrypt(body: ByteArray, uaPriv: PrivateKey, uaPub: ECPublicKey, auth: ByteArray): ByteArray {
        require(body.size > 21 + 65 + 16) { "short push body" }
        val salt = body.copyOfRange(0, 16)
        val idLen = body[20].toInt() and 0xff
        val asPubBytes = body.copyOfRange(21, 21 + idLen)
        val ct = body.copyOfRange(21 + idLen, body.size)
        val uaPubBytes = uncompressed(uaPub)
        val asPub = publicFromUncompressed(asPubBytes, uaPub)
        val ka = KeyAgreement.getInstance("ECDH")
        ka.init(uaPriv)
        ka.doPhase(asPub, true)
        val shared = ka.generateSecret()
        val ikm = hkdf(auth, shared, "WebPush: info\u0000".toByteArray() + uaPubBytes + asPubBytes, 32)
        val cek = hkdf(salt, ikm, "Content-Encoding: aes128gcm\u0000".toByteArray(), 16)
        val nonce = hkdf(salt, ikm, "Content-Encoding: nonce\u0000".toByteArray(), 12)
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(cek, "AES"), GCMParameterSpec(128, nonce))
        val rec = c.doFinal(ct)
        var end = rec.size
        while (end > 0 && rec[end - 1].toInt() == 0) end--
        require(end > 0 && rec[end - 1].toInt() == 2) { "bad record delimiter" }
        return rec.copyOf(end - 1)
    }
}
