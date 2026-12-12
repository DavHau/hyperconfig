// Cross-implementation test of the phone app's wire format (../app/src/
// main/java/com/davhau/voiceunlock/Protocol.kt) against the gateway's
// (../unlock.py), run by ./default.nix:
//   gen      a fresh P-256 key signs an approval message (SHA256withECDSA,
//            as the Keystore key does after the fingerprint) and a pairing
//            message; prints them with the key's id/fingerprint and a push
//            subscription (p256dh, auth, private key for the next step)
//   decrypt  RFC 8291 decryption of the body check.py encrypted to that
//            subscription; prints the plaintext
import com.davhau.voiceunlock.Protocol
import java.io.File
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec

fun p256() = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()

fun q(s: String) = "\"" + s + "\""

fun main(args: Array<String>) {
    when (args[0]) {
        "gen" -> {
            val kp = p256()
            val spki = kp.public.encoded
            val kid = Protocol.keyId(spki)
            val rid = "r-" + Protocol.b64u(ByteArray(9).also { SecureRandom().nextBytes(it) })
            val nonce = Protocol.b64u(ByteArray(16).also { SecureRandom().nextBytes(it) })
            val device = "4f1c2b9e0d7a"
            val expires = 1_900_000_000L
            fun sign(msg: ByteArray): String =
                Protocol.b64u(Signature.getInstance("SHA256withECDSA").apply { initSign(kp.private); update(msg) }.sign())
            val push = p256()
            val p256dh = Protocol.b64u(Protocol.uncompressed(push.public as ECPublicKey))
            val auth = Protocol.b64u(ByteArray(16).also { SecureRandom().nextBytes(it) })
            val endpoint = "https://ntfy.example/upAbc?up=1"
            val pid = "p-1"
            val challenge = Protocol.b64u(ByteArray(32).also { SecureRandom().nextBytes(it) })
            val spkiB64 = Protocol.b64u(spki)
            val out = listOf(
                "spki" to spkiB64, "kid" to kid, "fp" to Protocol.fingerprint(spki),
                "rid" to rid, "nonce" to nonce, "device" to device, "expires" to expires.toString(),
                "sig" to sign(Protocol.approvalMessage(rid, nonce, device, expires, kid)),
                "pid" to pid, "challenge" to challenge, "endpoint" to endpoint,
                "pairSig" to sign(Protocol.pairMessage(pid, challenge, spkiB64, endpoint, p256dh, auth)),
                "p256dh" to p256dh, "auth" to auth,
                "pushPriv" to Protocol.b64u(push.private.encoded), "pushPub" to Protocol.b64u(push.public.encoded),
            ).joinToString(",", "{", "}") { (k, v) -> q(k) + ":" + q(v) }
            println(out)
        }
        "decrypt" -> {
            val j = File(args[1]).readText()
            fun field(k: String) = Regex("\"$k\":\"([^\"]*)\"").find(j)!!.groupValues[1]
            val kf = KeyFactory.getInstance("EC")
            val priv = kf.generatePrivate(PKCS8EncodedKeySpec(Protocol.unb64u(field("pushPriv"))))
            val pub = kf.generatePublic(X509EncodedKeySpec(Protocol.unb64u(field("pushPub")))) as ECPublicKey
            val body = File(args[2]).readBytes()
            print(String(Protocol.webPushDecrypt(body, priv, pub, Protocol.unb64u(field("auth")))))
        }
    }
}
