package com.davhau.voiceunlock

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.lang.ref.WeakReference
import java.text.DateFormat
import java.util.Date
import kotlin.concurrent.thread

/**
 * "Approve admin access for <device> (<time>)?" -> fingerprint -> the
 * Keystore key signs the gateway's challenge -> POST /api/approve. After
 * the fingerprint the one-time code is shown too, as the alternative to
 * tapping Approve (Dave can read it out). Deny cancels the request.
 */
class ApproveActivity : Activity() {
    companion object {
        private var current: WeakReference<ApproveActivity>? = null
        fun finishFor(rid: String) {
            current?.get()?.let { a -> if (a.rid == rid) a.runOnUiThread { a.finish() } }
        }
    }

    private var rid: String = ""
    private lateinit var title: TextView
    private lateinit var status: TextView
    private lateinit var codeView: TextView
    private lateinit var approve: Button
    private lateinit var deny: Button
    private val ui = Handler(Looper.getMainLooper())
    private var info: org.json.JSONObject? = null
    private var code: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        current = WeakReference(this)
        build()
        load(intent)
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        load(intent)
    }

    private fun build() {
        val pad = (24 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(pad, pad, pad, pad)
        }
        title = TextView(this).apply { textSize = 22f; gravity = Gravity.CENTER }
        status = TextView(this).apply { textSize = 16f; gravity = Gravity.CENTER; setPadding(0, pad / 2, 0, pad / 2) }
        codeView = TextView(this).apply {
            textSize = 48f; gravity = Gravity.CENTER; typeface = Typeface.MONOSPACE
            letterSpacing = 0.15f; visibility = View.GONE
        }
        approve = Button(this).apply { text = "Approve with fingerprint"; setOnClickListener { authenticate() } }
        deny = Button(this).apply { text = "Deny"; setTextColor(Color.rgb(220, 60, 60)); setOnClickListener { doDeny() } }
        listOf(title, status, codeView, approve, deny).forEach { root.addView(it) }
        setContentView(root)
    }

    private fun load(i: android.content.Intent) {
        val r = i.data?.takeIf { it.scheme == "voiceunlock" && it.host == "approve" }?.lastPathSegment
        if (r == null || !Regex("[A-Za-z0-9_-]{16,64}").matches(r)) {
            finish(); return
        }
        rid = r
        code = i.getStringExtra("code")?.takeIf { Regex("\\d{6}").matches(it) }
        codeView.visibility = View.GONE
        approve.isEnabled = false
        title.text = "Admin access request"
        status.text = "Loading…"
        val store = Store(this)
        if (!store.enrolled) {
            status.text = "This phone is not paired yet. Open Voice Unlock to pair it."
            return
        }
        thread {
            val rep = try { Api.request(rid) } catch (e: Exception) { null }
            ui.post {
                if (rep == null || rep.status != 200) {
                    status.text = if (rep == null) "No connection to the voice gateway." else "This request is no longer open."
                    approve.isEnabled = false
                    deny.isEnabled = false
                    return@post
                }
                info = rep.body
                val name = rep.body.optString("deviceName")
                val time = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(rep.body.optLong("created", rep.body.optLong("expires") - 90) * 1000))
                title.text = "Approve admin access for $name ($time)?"
                status.text = "Expires in ${rep.body.optLong("expires") - System.currentTimeMillis() / 1000} s"
                approve.isEnabled = true
                deny.isEnabled = true
            }
        }
    }

    private fun authenticate() {
        val inf = info ?: return
        val store = Store(this)
        val kid = store.keyId ?: return
        val sig = Keys.approveSignature()
        if (sig == null) {
            status.text = "The fingerprint key is gone (a fingerprint was added or removed). Pair the phone again."
            store.clearEnrollment()
            return
        }
        val prompt = BiometricPrompt.Builder(this)
            .setTitle("Approve admin access")
            .setSubtitle(inf.optString("deviceName"))
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setNegativeButton("Cancel", mainExecutor) { _, _ -> }
            .build()
        prompt.authenticate(BiometricPrompt.CryptoObject(sig), CancellationSignal(), mainExecutor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    val s = result.cryptoObject?.signature ?: return
                    code?.let {
                        codeView.text = it.chunked(3).joinToString(" ")
                        codeView.visibility = View.VISIBLE
                    }
                    s.update(Protocol.approvalMessage(rid, inf.getString("nonce"), inf.getString("device"),
                        inf.getLong("expires"), kid))
                    val signature = Protocol.b64u(s.sign())
                    status.text = "Approving…"
                    approve.isEnabled = false
                    thread {
                        val rep = try { Api.approve(rid, kid, signature) } catch (e: Exception) { null }
                        ui.post {
                            when (rep?.body?.optString("status")) {
                                "ok" -> { status.text = "Trusted mode on."; ui.postDelayed({ finish() }, 1500) }
                                null -> status.text = "No connection. Say the code instead."
                                else -> status.text = "Refused: ${rep.body.optString("status")}"
                            }
                        }
                    }
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    status.text = errString
                }
            })
    }

    private fun doDeny() {
        deny.isEnabled = false
        approve.isEnabled = false
        thread {
            try { Api.deny(rid) } catch (e: Exception) { }
            ui.post { status.text = "Denied."; ui.postDelayed({ finish() }, 800) }
        }
        Pebble.dismiss(this)
    }

    override fun onDestroy() {
        if (current?.get() === this) current = null
        super.onDestroy()
    }
}
