package com.davhau.voiceunlock

import android.content.Context
import android.content.SharedPreferences

/** Non-secret app state (the keys live in the Android Keystore). */
class Store(ctx: Context) {
    private val p: SharedPreferences = ctx.getSharedPreferences("voice-unlock", Context.MODE_PRIVATE)

    var keyId: String? by str("kid")
    var spki: String? by str("spki")
    var enrolled: Boolean
        get() = p.getBoolean("enrolled", false)
        set(v) = p.edit().putBoolean("enrolled", v).apply()
    var pairId: String? by str("pid")
    var pairUrl: String? by str("pairUrl")

    /** UnifiedPush: our registration token, the distributor's endpoint. */
    var upToken: String? by str("upToken")
    var upDistributor: String? by str("upDistributor")
    var endpoint: String? by str("endpoint")
    var pushAuth: String? by str("pushAuth")
    /** An endpoint the distributor gave us that the gateway doesn't know yet. */
    var endpointPending: Boolean
        get() = p.getBoolean("endpointPending", false)
        set(v) = p.edit().putBoolean("endpointPending", v).apply()

    var codeInNotification: Boolean
        get() = p.getBoolean("codeInNotification", true)
        set(v) = p.edit().putBoolean("codeInNotification", v).apply()

    fun clearEnrollment() {
        p.edit().remove("kid").remove("spki").remove("enrolled").remove("pid").remove("pairUrl").apply()
    }

    private fun str(key: String) = object : kotlin.properties.ReadWriteProperty<Any?, String?> {
        override fun getValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>): String? = p.getString(key, null)
        override fun setValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>, value: String?) {
            p.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
        }
    }
}
