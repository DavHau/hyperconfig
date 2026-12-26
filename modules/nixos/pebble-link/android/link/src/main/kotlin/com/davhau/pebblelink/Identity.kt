package com.davhau.pebblelink

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.ByteArrayInputStream
import java.math.BigInteger
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.CertificateException
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import javax.security.auth.x500.X500Principal
import okhttp3.OkHttpClient
import org.json.JSONObject

/** The one server this build talks to: assets/pebble-link.json, added to the APK after compilation. */
class ServerConfig(val host: String, val port: Int, val certificates: List<X509Certificate>) {
    val base: String get() = "https://$host:$port"

    companion object {
        fun load(ctx: Context): ServerConfig? = try {
            parse(ctx.assets.open("pebble-link.json").use { it.readBytes().decodeToString() })
        } catch (_: java.io.FileNotFoundException) {
            null
        }

        fun parse(text: String): ServerConfig {
            val o = JSONObject(text)
            val factory = CertificateFactory.getInstance("X.509")
            val certs = o.getJSONArray("certificates").let { a ->
                (0 until a.length()).map {
                    factory.generateCertificate(ByteArrayInputStream(a.getString(it).encodeToByteArray())) as X509Certificate
                }
            }
            require(certs.isNotEmpty()) { "no server certificate" }
            return ServerConfig(o.getString("host"), o.getInt("port"), certs)
        }
    }
}

/** Accepts exactly the listed certificates; no CA, system or user, can vouch for the server. */
class PinnedTrustManager(private val pins: List<X509Certificate>) : X509TrustManager {
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException("no certificate")
        if (pins.none { MessageDigest.isEqual(it.encoded, leaf.encoded) }) {
            throw CertificateException("server certificate is not the pinned one")
        }
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?): Unit =
        throw CertificateException("not a server")

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

/** This phone's key: generated in the Android Keystore, never exportable, one per installation. */
object DeviceKey {
    private const val ALIAS = "pebble-link"
    private val store by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    @Synchronized
    fun certificate(): X509Certificate {
        (store.getCertificate(ALIAS) as? X509Certificate)?.let { return it }
        val now = System.currentTimeMillis()
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
            initialize(
                KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                    .setDigests(
                        KeyProperties.DIGEST_NONE,
                        KeyProperties.DIGEST_SHA256,
                        KeyProperties.DIGEST_SHA384,
                        KeyProperties.DIGEST_SHA512,
                    )
                    .setCertificateSubject(X500Principal("CN=pebble-link"))
                    .setCertificateSerialNumber(BigInteger.valueOf(now))
                    .setCertificateNotBefore(Date(now - TimeUnit.DAYS.toMillis(2)))
                    .setCertificateNotAfter(Date(now + TimeUnit.DAYS.toMillis(36500)))
                    .build(),
            )
        }.generateKeyPair()
        return store.getCertificate(ALIAS) as X509Certificate
    }

    /** SHA-256 of the public key, as `pebblectl devices` shows it. */
    fun fingerprint(): String = fingerprint(certificate())

    fun fingerprint(cert: X509Certificate): String = sha256Hex(cert.publicKey.encoded)

    val keyManager = object : X509ExtendedKeyManager() {
        override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = ALIAS
        override fun chooseEngineClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) = ALIAS
        override fun getClientAliases(type: String?, issuers: Array<out Principal>?) = arrayOf(ALIAS)
        override fun getCertificateChain(alias: String?) = arrayOf(certificate())
        override fun getPrivateKey(alias: String?): PrivateKey {
            certificate()
            return store.getKey(ALIAS, null) as PrivateKey
        }
        override fun getServerAliases(type: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun chooseServerAlias(type: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
    }
}

fun sha256Hex(bytes: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

fun httpClient(server: ServerConfig): OkHttpClient {
    val trust = PinnedTrustManager(server.certificates)
    val tls = SSLContext.getInstance("TLS").apply { init(arrayOf(DeviceKey.keyManager), arrayOf(trust), null) }
    return OkHttpClient.Builder()
        .sslSocketFactory(tls.socketFactory, trust)
        .hostnameVerifier { host, _ -> host == server.host }
        .followRedirects(false)
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(60, TimeUnit.SECONDS)
        .build()
}
