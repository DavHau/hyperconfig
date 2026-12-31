package com.davhau.phoneadb

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.interfaces.RSAPublicKey
import java.security.spec.AlgorithmParameterSpec
import java.security.spec.ECGenParameterSpec
import java.security.spec.RSAKeyGenParameterSpec
import java.util.Base64
import java.util.Date
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import javax.security.auth.x500.X500Principal

/** A key pair made in the Android Keystore: it cannot be read out, not even by this app, and is in no backup. */
open class KeystoreKey(
    private val alias: String,
    private val algorithm: String,
    private val spec: AlgorithmParameterSpec,
    private val more: KeyGenParameterSpec.Builder.() -> Unit = {},
) {
    private val store by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    @Synchronized
    fun certificate(): X509Certificate {
        (store.getCertificate(alias) as? X509Certificate)?.let { return it }
        val now = System.currentTimeMillis()
        KeyPairGenerator.getInstance(algorithm, "AndroidKeyStore").apply {
            initialize(
                // DECRYPT is for RSA only, see AdbKey.
                KeyGenParameterSpec.Builder(
                    alias,
                    KeyProperties.PURPOSE_SIGN or if (algorithm == KeyProperties.KEY_ALGORITHM_RSA) KeyProperties.PURPOSE_DECRYPT else 0,
                )
                    .setAlgorithmParameterSpec(spec)
                    .setDigests(
                        KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_SHA384, KeyProperties.DIGEST_SHA512,
                    )
                    .setCertificateSubject(X500Principal("CN=phone-adb"))
                    .setCertificateSerialNumber(BigInteger.valueOf(now))
                    .setCertificateNotBefore(Date(now - TimeUnit.DAYS.toMillis(2)))
                    .setCertificateNotAfter(Date(now + TimeUnit.DAYS.toMillis(36500)))
                    .apply(more)
                    .build(),
            )
        }.generateKeyPair()
        return store.getCertificate(alias) as X509Certificate
    }

    fun privateKey(): PrivateKey {
        certificate()
        return store.getKey(alias, null) as PrivateKey
    }

    val manager = object : X509ExtendedKeyManager() {
        override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = alias
        override fun chooseEngineClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) = alias
        override fun getClientAliases(type: String?, issuers: Array<out Principal>?) = arrayOf(alias)
        override fun getCertificateChain(alias: String?) = arrayOf(certificate())
        override fun getPrivateKey(alias: String?) = privateKey()
        override fun getServerAliases(type: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun chooseServerAlias(type: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
    }
}

/** This app's key for the phone's own adbd, as ~/.android/adbkey is a computer's. */
object AdbKey : KeystoreKey(
    "adb",
    KeyProperties.KEY_ALGORITHM_RSA,
    RSAKeyGenParameterSpec(2048, RSAKeyGenParameterSpec.F4),
    {
        setSignaturePaddings(KeyProperties.SIGNATURE_PADDING_RSA_PKCS1, KeyProperties.SIGNATURE_PADDING_RSA_PSS)
        // TLS 1.3: Android's TLS pads by itself and asks the Keystore for the bare RSA operation.
        setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
    },
) {
    /** adbd shows no certificate worth checking; who answers is found out differently (Recovery.session). */
    private val anyone = object : X509TrustManager {
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, type: String?) = Unit
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, type: String?): Unit = throw CertificateException("not a server")
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    val tls: SSLContext by lazy { SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(manager), arrayOf(anyone), null) } }

    fun adbPublicKey() = encode(certificate().publicKey as RSAPublicKey)

    /** As in adbkey.pub; the name is what Android lists under Paired devices. */
    fun encode(key: RSAPublicKey): ByteArray {
        val word = BigInteger.ONE.shiftLeft(32)
        val b = ByteBuffer.allocate(4 + 4 + 256 + 256 + 4).order(ByteOrder.LITTLE_ENDIAN)
        fun number(n: BigInteger) = b.put(n.toByteArray().reversedArray().copyOf(257), 0, 256)
        b.putInt(64)
        b.putInt(key.modulus.mod(word).modInverse(word).negate().toInt())
        number(key.modulus)
        number(BigInteger.ONE.shiftLeft(4096).mod(key.modulus))
        b.putInt(key.publicExponent.toInt())
        return (Base64.getEncoder().encodeToString(b.array()) + " phone-adb@this-phone\u0000").toByteArray()
    }
}

/** This phone's identity for the server. */
object LinkKey : KeystoreKey("link", KeyProperties.KEY_ALGORITHM_EC, ECGenParameterSpec("secp256r1")) {
    /** SHA-256 of the certificate, as `phoneadb status` shows it. */
    val fingerprint: String by lazy { sha256(certificate().encoded) }

    fun tls(pins: List<X509Certificate>): SSLContext =
        SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(manager), arrayOf(Pinned(pins)), null) }
}

/** Accepts exactly the listed certificates; no CA can vouch for the server. */
class Pinned(private val pins: List<X509Certificate>) : X509TrustManager {
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, type: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("no certificate")
        if (pins.none { MessageDigest.isEqual(it.encoded, leaf.encoded) }) throw CertificateException("not the pinned server certificate")
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, type: String?): Unit = throw CertificateException("not a server")
    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

fun sha256(data: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
