package com.davhau.phoneadb

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Intent
import android.os.Bundle
import android.provider.Settings
import android.view.View
import android.view.WindowInsets
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import java.text.DateFormat
import java.util.Date

/** One screen: the switch, how things stand, and the one next step if there is one. */
class MainActivity : Activity() {
    private lateinit var switch: Switch
    private lateinit var adb: TextView
    private lateinit var link: TextView
    private lateinit var hint: TextView
    private lateinit var action: Button
    private lateinit var small: TextView

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        Core.start(this)
        val gap = (16 * resources.displayMetrics.density).toInt()
        fun text(sp: Float) = TextView(this).apply {
            textSize = sp
            setPadding(0, gap, 0, 0)
        }
        switch = Switch(this).apply {
            setText(R.string.app_name)
            textSize = 22f
            isChecked = Core.recovery.enabled
            setOnCheckedChangeListener { _, on -> Core.switch(on) }
        }
        adb = text(18f)
        link = text(18f).apply { setPadding(0, gap / 4, 0, 0) }
        hint = text(16f)
        action = Button(this)
        small = text(13f).apply {
            alpha = 0.7f
            setTextIsSelectable(true)
        }
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            for (v in listOf(switch, adb, link, hint, action, small)) {
                addView(v, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))
            }
        }
        setContentView(
            ScrollView(this).apply {
                addView(column)
                clipToPadding = false
                setOnApplyWindowInsetsListener { v, insets ->
                    val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                    v.setPadding(bars.left + gap, bars.top + gap, bars.right + gap, bars.bottom + gap)
                    WindowInsets.CONSUMED
                }
            },
        )
    }

    override fun onResume() {
        super.onResume()
        // Also after "Force stop", which ends the service until the app is opened.
        if (Core.recovery.enabled) LinkService.start(this)
        Core.listener = { runOnUiThread(::show) }
        show()
    }

    override fun onPause() {
        Core.listener = null
        super.onPause()
    }

    private fun show() {
        val r = Core.recovery
        adb.setText(Texts.adb(r))
        link.setText(Texts.link(Core.tunnel.state))
        val developer = Settings.Global.getInt(contentResolver, Settings.Global.DEVELOPMENT_SETTINGS_ENABLED, 0) == 1
        val notify = getSystemService(NotificationManager::class.java).areNotificationsEnabled()
        when {
            !switch.isChecked -> next(if (r.stillOpen) R.string.hint_off_open else R.string.hint_off)
            // The code is typed into a notification.
            !notify -> next(R.string.hint_notifications, R.string.allow) { askForNotifications() }
            !developer -> next(R.string.need_developer_text, R.string.open_settings) { startActivity(Intent(Settings.ACTION_DEVICE_INFO_SETTINGS)) }
            r.need == Need.PAIRING -> next(R.string.hint_pairing, R.string.pair_start) { startPairing() }
            r.need != null -> next(r.need!!.text, R.string.try_again) { r.check(now = true) }
            r.phase == Recovery.Phase.FAILED -> next(R.string.hint_failed, R.string.try_again) { r.check(now = true) }
            r.phase == Recovery.Phase.NO_WIFI -> next(R.string.hint_no_wifi)
            else -> next(null)
        }
        small.text = buildString {
            appendLine("${getString(R.string.version)} ${Core.version()}")
            Core.tunnel.server?.let { appendLine("${getString(R.string.server)} ${it.host}") }
            appendLine("${getString(R.string.key)} ${LinkKey.fingerprint.take(16)}")
            if (r.lastTime > 0) appendLine("${DateFormat.getDateTimeInstance().format(Date(r.lastTime * 1000))}: ${r.lastText}")
        }
    }

    private fun next(text: Int?, button: Int? = null, step: () -> Unit = {}) {
        hint.visibility = if (text == null) View.GONE else View.VISIBLE
        text?.let(hint::setText)
        action.visibility = if (button == null) View.GONE else View.VISIBLE
        button?.let(action::setText)
        action.setOnClickListener { step() }
    }

    private fun askForNotifications() {
        if (shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS) || !asked) {
            asked = true
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 0)
        } else {
            startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
        }
    }

    private var asked = false

    private fun startPairing() {
        Notices.pairing(this, R.string.pair_text)
        // The extras scroll to the entry; a Settings app that does not know them ignores them.
        val key = "toggle_adb_wireless"
        startActivity(
            Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS).putExtra(":settings:fragment_args_key", key)
                .putExtra(":settings:show_fragment_args", Bundle().apply { putString(":settings:fragment_args_key", key) }),
        )
    }
}
