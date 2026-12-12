package com.davhau.voiceunlock

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.concurrent.thread
import org.json.JSONArray
import org.json.JSONObject

/**
 * Setup and status. Pairing: the gateway hands out a challenge, the app
 * makes the fingerprint-bound Keystore key with that challenge in its
 * attestation, signs (challenge, key, push subscription) with it after a
 * fingerprint, submits, and opens the gateway's /pair/<id> page in the
 * browser, where Dave logs in with his passkey and compares the
 * fingerprint shown in both places. Only then can the key approve.
 */
class MainActivity : Activity() {
    private val ui = Handler(Looper.getMainLooper())
    private lateinit var store: Store
    private lateinit var status: TextView
    private lateinit var fp: TextView
    private lateinit var pair: Button
    private lateinit var push: Button
    private lateinit var confirmEndpoint: Button
    private lateinit var unpair: Button

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        store = Store(this)
        Notify.channels(this)
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
        val pad = (20 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(pad, pad, pad, pad) }
        root.addView(TextView(this).apply { text = "Voice Unlock"; textSize = 26f })
        status = TextView(this).apply { textSize = 16f; setPadding(0, pad / 2, 0, pad / 2) }
        fp = TextView(this).apply { textSize = 28f; typeface = Typeface.MONOSPACE; gravity = Gravity.CENTER }
        push = Button(this).apply { text = "1. Connect push (ntfy)"; setOnClickListener { registerPush() } }
        pair = Button(this).apply { text = "2. Pair this phone"; setOnClickListener { startPairing() } }
        confirmEndpoint = Button(this).apply { text = "Confirm new push address"; setOnClickListener { sendEndpoint() } }
        unpair = Button(this).apply { text = "Forget pairing"; setOnClickListener { forget() } }
        val codeBox = CheckBox(this).apply {
            text = "Show the code in the notification (mirrors to the Pebble)"
            isChecked = store.codeInNotification
            setOnCheckedChangeListener { _, v -> store.codeInNotification = v }
        }
        listOf(status, fp, push, pair, confirmEndpoint, unpair, codeBox).forEach { root.addView(it) }
        root.addView(TextView(this).apply {
            textSize = 13f
            setPadding(0, pad, 0, 0)
            text = "Gateway: ${Api.BASE}\nPebble watchapp: ${Api.BASE}/pebble/voice-unlock.pbw\n" +
                "Push needs the ntfy app with its UnifiedPush server set to your ntfy server."
        })
        setContentView(ScrollView(this).apply { addView(root) })
    }

    override fun onResume() {
        super.onResume()
        refresh()
    }

    private fun refresh() {
        val bm = getSystemService(BiometricManager::class.java)
        val bio = bm.canAuthenticate(BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_SUCCESS
        val lines = mutableListOf<String>()
        if (!bio) lines += "No strong fingerprint enrolled: add one in Settings first."
        lines += when {
            Up.distributors(this).isEmpty() -> "Push: install the ntfy app (F-Droid) for instant requests."
            store.endpoint == null -> "Push: not connected yet."
            else -> "Push: connected via ${store.upDistributor}."
        }
        val pid = store.pairId
        lines += when {
            store.enrolled && Keys.hasApproveKey() -> "Paired. Requests pop up here; approve with your fingerprint."
            pid != null -> "Pairing waits for your passkey confirmation in the browser."
            else -> "Not paired."
        }
        status.text = lines.joinToString("\n")
        fp.text = store.spki?.let { Protocol.fingerprint(Protocol.unb64u(it)) } ?: ""
        fp.visibility = if (store.spki != null && !store.enrolled) View.VISIBLE else View.GONE
        pair.isEnabled = bio && !store.enrolled
        confirmEndpoint.visibility = if (store.enrolled && store.endpointPending) View.VISIBLE else View.GONE
        unpair.visibility = if (store.enrolled || pid != null) View.VISIBLE else View.GONE
        if (pid != null && !store.enrolled) pollPairing(pid)
    }

    private fun registerPush() {
        if (!Up.register(this, store)) {
            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://f-droid.org/packages/io.heckel.ntfy/")))
            return
        }
        status.text = "Asked ${store.upDistributor} for a push address…"
        ui.postDelayed({ refresh() }, 2000)
    }

    /** One fingerprint-gated signature over [msg] with the approve key. */
    private fun signWithFingerprint(title: String, msg: () -> ByteArray, done: (String?) -> Unit) {
        val sig = Keys.approveSignature() ?: return done(null)
        BiometricPrompt.Builder(this).setTitle(title).setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setNegativeButton("Cancel", mainExecutor) { _, _ -> done(null) }.build()
            .authenticate(BiometricPrompt.CryptoObject(sig), CancellationSignal(), mainExecutor,
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                        val s = r.cryptoObject?.signature ?: return done(null)
                        s.update(msg())
                        done(Protocol.b64u(s.sign()))
                    }

                    override fun onAuthenticationError(code: Int, err: CharSequence) {
                        status.text = err
                        done(null)
                    }
                })
    }

    private fun startPairing() {
        if (store.endpoint == null && Up.distributors(this).isNotEmpty()) {
            status.text = "Connect push first (step 1)."
            return
        }
        pair.isEnabled = false
        status.text = "Contacting the gateway…"
        thread {
            val rep = try { Api.pairStart() } catch (e: Exception) { null }
            ui.post {
                val pid = rep?.body?.optString("pid")
                val challenge = rep?.body?.optString("challenge")
                if (rep == null || rep.status != 200 || pid.isNullOrEmpty() || challenge.isNullOrEmpty()) {
                    status.text = "Gateway unreachable or busy: ${rep?.body ?: "no connection"}"
                    pair.isEnabled = true
                    return@post
                }
                val (spki, chain, strongBox) = Keys.newApproveKey(this, Protocol.unb64u(challenge))
                val spkiB64 = Protocol.b64u(spki)
                store.spki = spkiB64
                store.keyId = Protocol.keyId(spki)
                val sub = Up.subscription(store)
                val msg = Protocol.pairMessage(pid, challenge, spkiB64, sub?.optString("endpoint") ?: "",
                    sub?.optString("p256dh") ?: "", sub?.optString("auth") ?: "")
                signWithFingerprint("Pair Voice Unlock", { msg }) { sig ->
                    if (sig == null) { pair.isEnabled = true; return@signWithFingerprint }
                    val body = JSONObject().put("pid", pid).put("spki", spkiB64).put("sig", sig)
                        .put("name", "${android.os.Build.MODEL}${if (strongBox) " (StrongBox)" else ""}")
                        .put("attestation", JSONArray(chain.map { Protocol.b64u(it) }))
                    if (sub != null) body.put("push", sub)
                    thread {
                        val r = try { Api.pairSubmit(body) } catch (e: Exception) { null }
                        ui.post {
                            if (r?.body?.optString("status") != "ok") {
                                status.text = "Pairing refused: ${r?.body ?: "no connection"}"
                                pair.isEnabled = true
                                return@post
                            }
                            store.pairId = pid
                            store.pairUrl = r.body.optString("url")
                            refresh()
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(r.body.optString("url"))))
                        }
                    }
                }
            }
        }
    }

    private fun pollPairing(pid: String) {
        thread {
            val r = try { Api.pairStatus(pid) } catch (e: Exception) { null }
            ui.post {
                when (r?.body?.optString("status")) {
                    "enrolled" -> { store.enrolled = true; store.pairId = null; store.endpointPending = false; refresh() }
                    "unknown" -> { store.pairId = null; refresh() }
                }
            }
        }
    }

    private fun sendEndpoint() {
        val sub = Up.subscription(store) ?: return
        val kid = store.keyId ?: return
        val ts = System.currentTimeMillis() / 1000
        signWithFingerprint("Confirm new push address", {
            Protocol.endpointMessage(kid, sub.getString("endpoint"), sub.getString("p256dh"), sub.getString("auth"), ts)
        }) { sig ->
            if (sig == null) return@signWithFingerprint
            thread {
                val r = try { Api.endpoint(JSONObject().put("kid", kid).put("push", sub).put("ts", ts).put("sig", sig)) } catch (e: Exception) { null }
                ui.post {
                    if (r?.body?.optString("status") == "ok") store.endpointPending = false
                    status.text = "Push address: ${r?.body?.optString("status") ?: "no connection"}"
                    ui.postDelayed({ refresh() }, 1500)
                }
            }
        }
    }

    private fun forget() {
        Keys.deleteApproveKey()
        store.clearEnrollment()
        status.text = "Forgotten here. Remove the key on ${Api.BASE}/keys too."
        refresh()
    }
}
