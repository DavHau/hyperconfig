package com.davhau.voiceunlock

import android.app.BroadcastOptions
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import java.util.UUID
import org.json.JSONObject

/**
 * UnifiedPush (spec AND_3, https://unifiedpush.org/developers/spec/android/)
 * by hand: no library, so the APK has no dependency but Kotlin's stdlib.
 * The distributor is the ntfy app (its UnifiedPush default server set to
 * Dave's ntfy): one persistent connection for every app on the phone,
 * already exempt from battery optimisation; a second socket of our own
 * would be killed by Doze or cost a second foreground service.
 */
object Up {
    const val REGISTER = "org.unifiedpush.android.distributor.REGISTER"
    private const val UNREGISTER = "org.unifiedpush.android.distributor.UNREGISTER"
    private const val ACK = "org.unifiedpush.android.distributor.MESSAGE_ACK"
    const val PREFERRED = "io.heckel.ntfy"

    fun distributors(ctx: Context): List<String> =
        ctx.packageManager.queryBroadcastReceivers(Intent(REGISTER), 0)
            .map { it.activityInfo.packageName }.distinct().filter { it != ctx.packageName }

    fun register(ctx: Context, store: Store): Boolean {
        val all = distributors(ctx)
        val d = store.upDistributor?.takeIf { it in all } ?: (if (PREFERRED in all) PREFERRED else all.firstOrNull())
            ?: return false
        val token = store.upToken ?: UUID.randomUUID().toString().also { store.upToken = it }
        store.upDistributor = d
        val pi = PendingIntent.getBroadcast(ctx, 0, Intent("org.unifiedpush.dummy_app"), PendingIntent.FLAG_IMMUTABLE)
        val i = Intent(REGISTER).apply {
            `package` = d
            putExtra("token", token)
            putExtra("features", arrayOf("org.unifiedpush.android.distributor.feature.BYTES_MESSAGE"))
            putExtra("application", ctx.packageName)
            putExtra("pi", pi)
            putExtra("message", "Voice Unlock")
        }
        if (Build.VERSION.SDK_INT >= 34) {
            ctx.sendBroadcast(i, null, BroadcastOptions.makeBasic().setShareIdentityEnabled(true).toBundle())
        } else {
            ctx.sendBroadcast(i)
        }
        return true
    }

    fun ack(ctx: Context, store: Store, id: String?) {
        val d = store.upDistributor ?: return
        if (id == null) return
        ctx.sendBroadcast(Intent(ACK).apply {
            `package` = d
            putExtra("token", store.upToken)
            putExtra("id", id)
        })
    }

    /** The push subscription the gateway encrypts to (null before an endpoint). */
    fun subscription(store: Store): JSONObject? {
        val ep = store.endpoint ?: return null
        val (_, pub) = Keys.pushKey()
        val auth = store.pushAuth ?: Protocol.b64u(ByteArray(16).also { java.security.SecureRandom().nextBytes(it) })
            .also { store.pushAuth = it }
        return JSONObject().put("endpoint", ep).put("p256dh", Protocol.b64u(Protocol.uncompressed(pub))).put("auth", auth)
    }
}

class PushReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        val store = Store(ctx)
        // Only messages for the token we registered (other apps can send us
        // broadcasts; the payload is authenticated by its encryption too).
        if (store.upToken == null || intent.getStringExtra("token") != store.upToken) return
        when (intent.action) {
            "org.unifiedpush.android.connector.NEW_ENDPOINT" -> {
                val ep = intent.getStringExtra("endpoint") ?: return
                if (ep != store.endpoint) {
                    store.endpoint = ep
                    if (store.enrolled) {
                        store.endpointPending = true
                        Notify.endpointChanged(ctx)
                    }
                }
            }
            "org.unifiedpush.android.connector.UNREGISTERED" -> {
                store.endpoint = null
            }
            "org.unifiedpush.android.connector.MESSAGE" -> {
                val bytes = intent.getByteArrayExtra("bytesMessage") ?: return
                Up.ack(ctx, store, intent.getStringExtra("id"))
                val msg = try {
                    val (priv, pub) = Keys.pushKey()
                    JSONObject(String(Protocol.webPushDecrypt(bytes, priv, pub, Protocol.unb64u(store.pushAuth ?: return))))
                } catch (e: Exception) {
                    return // not ours, or tampered: drop
                }
                when (msg.optString("t")) {
                    "req" -> {
                        val req = PushRequest.from(msg) ?: return
                        // ntfy replays its cache after a reconnect: skip stale ones.
                        val expires = if (req.code != null) req.codeExpires else req.expires
                        if (expires * 1000 <= System.currentTimeMillis()) return
                        Notify.request(ctx, req, store.codeInNotification && req.code != null)
                        if (req.code != null) Pebble.show(ctx, req)
                    }
                    "done" -> {
                        Notify.done(ctx, msg.optString("rid"))
                        Pebble.dismiss(ctx)
                    }
                }
            }
        }
    }
}

/** An unlock request as the push carries it (code null: spoken codes are locked). */
data class PushRequest(val rid: String, val deviceName: String, val code: String?, val codeExpires: Long,
                       val created: Long, val expires: Long) {
    companion object {
        fun from(o: JSONObject): PushRequest? {
            val rid = o.optString("rid").takeIf { Regex("[A-Za-z0-9_-]{16,64}").matches(it) } ?: return null
            val code = o.optString("code").takeIf { Regex("\\d{6}").matches(it) }
            return PushRequest(rid, o.optString("deviceName", "voice satellite").take(40), code,
                o.optLong("codeExpires"), o.optLong("created"), o.optLong("expires"))
        }
    }
}
