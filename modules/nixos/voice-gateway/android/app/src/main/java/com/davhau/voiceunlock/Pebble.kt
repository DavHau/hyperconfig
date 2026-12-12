package com.davhau.voiceunlock

import android.content.Context
import android.content.Intent
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/**
 * The code to the Pebble watchapp (../../../../../../../../pebble), over
 * PebbleKit's classic intents, which both Pebble apps on Android serve:
 * Core Devices' app (coredevices.coreapp, libpebble3's PebbleKitClassic)
 * and Gadgetbridge (nodomain.freeyourgadget.gadgetbridge, with
 * "Allow third-party apps" / PebbleKit enabled in its Pebble settings).
 * START opens the watchapp, SEND hands it the AppMessage. Without the
 * watchapp, the notification (with the code) mirrors to the watch anyway.
 */
object Pebble {
    val APP_UUID: UUID = UUID.fromString(BuildConfig.PEBBLE_UUID)
    private val PEBBLE_APPS = listOf("coredevices.coreapp", "nodomain.freeyourgadget.gadgetbridge")
    const val KEY_CODE = 0
    const val KEY_DEVICE = 1
    const val KEY_EXPIRES_IN = 2
    const val KEY_DISMISS = 3

    private fun installed(ctx: Context) = PEBBLE_APPS.filter {
        try {
            ctx.packageManager.getPackageInfo(it, 0); true
        } catch (e: Exception) {
            false
        }
    }

    /** The AppMessage dictionary in PebbleKit's JSON form (PebbleDictionary.toJsonString). */
    fun dictionary(code: String, device: String, expiresIn: Int): String = JSONArray()
        .put(tuple(KEY_CODE, "string", code))
        .put(tuple(KEY_DEVICE, "string", device.take(30)))
        .put(JSONObject().put("key", KEY_EXPIRES_IN).put("type", "int").put("length", 4).put("value", expiresIn))
        .toString()

    private fun tuple(key: Int, type: String, value: String) =
        JSONObject().put("key", key).put("type", type).put("length", 0).put("value", value)

    fun show(ctx: Context, r: PushRequest) {
        val left = (r.codeExpires - System.currentTimeMillis() / 1000).toInt().coerceIn(1, 120)
        val code = r.code ?: return
        send(ctx, dictionary(code, r.deviceName, left), start = true)
    }

    fun dismiss(ctx: Context) {
        send(ctx, JSONArray().put(JSONObject().put("key", KEY_DISMISS).put("type", "uint").put("length", 1).put("value", 1)).toString(), start = false)
    }

    private fun send(ctx: Context, json: String, start: Boolean) {
        for (pkg in installed(ctx)) {
            if (start) {
                ctx.sendBroadcast(Intent("com.getpebble.action.app.START").setPackage(pkg).putExtra("uuid", APP_UUID))
            }
            ctx.sendBroadcast(Intent("com.getpebble.action.app.SEND").setPackage(pkg)
                .putExtra("uuid", APP_UUID).putExtra("transaction_id", 1).putExtra("msg_data", json))
        }
    }
}
