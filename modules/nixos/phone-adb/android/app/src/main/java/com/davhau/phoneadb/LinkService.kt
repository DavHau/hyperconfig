package com.davhau.phoneadb

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import java.io.FileDescriptor
import java.io.PrintWriter
import org.json.JSONObject

/** The app's two halves, once per process. */
object Core {
    lateinit var recovery: Recovery
        private set
    lateinit var tunnel: Tunnel
        private set
    private lateinit var app: Context
    private var started = false

    /** The open activity's way to hear about changes. */
    @Volatile var listener: (() -> Unit)? = null

    @Synchronized
    fun start(ctx: Context) {
        if (started) return
        started = true
        app = ctx.applicationContext
        recovery = Recovery(app, ::changed) { tunnel.dropStreams() }
        tunnel = Tunnel(app, { recovery.guard }, ::status, ::shown)
        tunnel.switch(recovery.enabled)
        tunnel.start()
        recovery.start()
        if (recovery.enabled) schedule()
    }

    fun switch(on: Boolean) {
        // The service ends last: closing the port needs it, as adb's shell reads the nonce from its dump (Recovery.knows).
        recovery.switch(on) {
            app.mainExecutor.execute { if (!recovery.enabled) app.stopService(Intent(app, LinkService::class.java)) }
        }
        tunnel.switch(on)
        if (on) {
            LinkService.start(app)
            schedule()
        }
    }

    fun onWatchdog() {
        if (!recovery.enabled) return
        schedule()
        tunnel.onWatchdog()
        recovery.onWatchdog()
    }

    private fun changed() {
        tunnel.report()
        shown()
    }

    private fun shown() {
        Notices.refresh(app)
        listener?.invoke()
    }

    fun version(): String = app.packageManager.getPackageInfo(app.packageName, 0).versionName!!

    /** What `phoneadb status` shows on the server. */
    private fun status() = JSONObject()
        .put("version", version())
        .put("port5555", recovery.guarded)
        .put("state", recovery.phase.name.lowercase().replace('_', '-'))
        .put("needs", recovery.need?.code ?: JSONObject.NULL)
        .put("notifications", app.getSystemService(NotificationManager::class.java).areNotificationsEnabled())
        .put(
            "lastRecovery",
            if (recovery.lastTime == 0L) JSONObject.NULL
            else JSONObject().put("ok", recovery.lastOk).put("text", recovery.lastText).put("time", recovery.lastTime),
        )

    fun describe() = buildString {
        if (!started) return@buildString
        appendLine("version: ${version()}")
        appendLine("adb: ${recovery.phase} ${recovery.need?.code ?: ""}")
        appendLine("link: ${tunnel.state}")
        appendLine("key: ${LinkKey.fingerprint}")
        recovery.nonce?.let { appendLine("nonce: $it") }
    }

    /** Also the clock for retries while the phone sleeps. */
    private fun schedule() {
        val intent = PendingIntent.getBroadcast(app, 0, Intent(app, WakeReceiver::class.java).setAction(WakeReceiver.WATCHDOG), PendingIntent.FLAG_IMMUTABLE)
        app.getSystemService(AlarmManager::class.java)
            .setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + 10 * 60_000, intent)
    }
}

/** Keeps the process alive and its network open while the phone dozes. */
class LinkService : Service() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Core.start(this)
        if (!Core.recovery.enabled) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForeground(Notices.LINK, Notices.link(this), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } catch (e: Exception) {
            Log.w(TAG, "cannot run in the foreground", e)
            stopSelf()
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** `adb shell dumpsys activity service com.davhau.phoneadb/.LinkService`; Android lets only adb's shell and the system do that. */
    override fun dump(fd: FileDescriptor?, writer: PrintWriter, args: Array<out String>?) = writer.print(Core.describe())

    companion object {
        fun start(ctx: Context) {
            try {
                ctx.startForegroundService(Intent(ctx, LinkService::class.java))
            } catch (e: Exception) {
                // Not allowed from the background without the battery exemption: the alarm tries again.
                Log.w(TAG, "foreground service not allowed now: ${e.message}")
            }
        }
    }
}

/** After a restart, an update and by the alarm. */
class WakeReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        Log.i(TAG, "woken by ${intent.action}")
        Core.start(ctx)
        if (Core.recovery.enabled) LinkService.start(ctx)
        if (intent.action == WATCHDOG) Core.onWatchdog()
    }

    companion object {
        const val WATCHDOG = "com.davhau.phoneadb.WATCHDOG"
    }
}

/** The code typed into the notification, and its "try again". */
class ReplyReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        Core.start(ctx)
        if (intent.action == RETRY) return Core.recovery.check(now = true)
        val code = RemoteInput.getResultsFromIntent(intent)?.getCharSequence(CODE)?.filter { it.isDigit() }?.toString() ?: return
        if (code.length != 6) return Notices.pairing(ctx, R.string.pair_wrong)
        Notices.pairing(ctx, R.string.pair_working, input = false)
        Core.recovery.pair(code) {
            when (it) {
                Pairing.Result.PAIRED -> Notices.paired(ctx)
                Pairing.Result.WRONG_CODE -> Notices.pairing(ctx, R.string.pair_wrong)
                Pairing.Result.NOT_HERE -> Notices.pairing(ctx, R.string.pair_no_window)
            }
        }
    }

    companion object {
        const val CODE = "code"
        const val RETRY = "retry"
    }
}

object Notices {
    const val LINK = 1
    private const val NEED = 2
    private const val PAIR = 3

    private fun manager(ctx: Context) = ctx.getSystemService(NotificationManager::class.java)

    private fun builder(ctx: Context, channel: String, name: Int, importance: Int): Notification.Builder {
        manager(ctx).createNotificationChannel(
            NotificationChannel(channel, ctx.getString(name), importance).apply { setSound(null, null) },
        )
        return Notification.Builder(ctx, channel).setSmallIcon(R.drawable.ic_stat).setContentIntent(open(ctx))
    }

    private fun open(ctx: Context) =
        PendingIntent.getActivity(ctx, 0, Intent(ctx, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)

    fun link(ctx: Context): Notification = builder(ctx, "link", R.string.channel_link, NotificationManager.IMPORTANCE_MIN)
        .setContentTitle(ctx.getString(R.string.app_name))
        .setContentText(ctx.getString(Texts.adb(Core.recovery)) + " · " + ctx.getString(Texts.link(Core.tunnel.state)))
        .setOngoing(true)
        .build()

    /** The service's line, and what only the person can do. */
    fun refresh(ctx: Context) {
        val recovery = Core.recovery
        if (recovery.enabled) manager(ctx).notify(LINK, link(ctx))
        val need = recovery.need
        // Before the first pairing the app itself says it.
        if (need == null || (need == Need.PAIRING && recovery.lastTime == 0L)) return manager(ctx).cancel(NEED)
        val text = ctx.getString(need.text)
        val notice = builder(ctx, "need", R.string.channel_need, NotificationManager.IMPORTANCE_HIGH)
            .setContentTitle(ctx.getString(need.title)).setContentText(text).setStyle(Notification.BigTextStyle().bigText(text))
            .setOnlyAlertOnce(true)
        if (need != Need.PAIRING) {
            val retry = PendingIntent.getBroadcast(
                ctx, 1, Intent(ctx, ReplyReceiver::class.java).setAction(ReplyReceiver.RETRY), PendingIntent.FLAG_IMMUTABLE,
            )
            notice.addAction(Notification.Action.Builder(null, ctx.getString(R.string.try_again), retry).build())
        }
        manager(ctx).notify(NEED, notice.build())
    }

    /** A reply field, because Android closes its pairing window when another app comes to the front. */
    fun pairing(ctx: Context, text: Int, input: Boolean = true) {
        val notice = builder(ctx, "pair", R.string.channel_pair, NotificationManager.IMPORTANCE_HIGH)
            .setContentTitle(ctx.getString(R.string.pair_title)).setContentText(ctx.getString(text))
            .setStyle(Notification.BigTextStyle().bigText(ctx.getString(text)))
        if (input) {
            // Mutable: Android puts the typed text into it. It names its receiver, which is not exported.
            val reply = PendingIntent.getBroadcast(
                ctx, 2, Intent(ctx, ReplyReceiver::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val field = RemoteInput.Builder(ReplyReceiver.CODE).setLabel(ctx.getString(R.string.pair_code)).build()
            notice.addAction(Notification.Action.Builder(null, ctx.getString(R.string.pair_enter), reply).addRemoteInput(field).build())
        }
        manager(ctx).notify(PAIR, notice.build())
    }

    fun paired(ctx: Context) {
        manager(ctx).notify(
            PAIR,
            builder(ctx, "pair", R.string.channel_pair, NotificationManager.IMPORTANCE_HIGH)
                .setContentTitle(ctx.getString(R.string.pair_done)).setContentText(ctx.getString(R.string.pair_done_text))
                .setAutoCancel(true).setTimeoutAfter(60_000).build(),
        )
    }
}

object Texts {
    fun adb(r: Recovery): Int = when (r.phase) {
        Recovery.Phase.OFF -> R.string.adb_off
        Recovery.Phase.STARTING, Recovery.Phase.WORKING -> R.string.adb_working
        Recovery.Phase.OPEN -> R.string.adb_open
        Recovery.Phase.NO_WIFI -> R.string.adb_no_wifi
        Recovery.Phase.NEEDS_PERSON -> r.need!!.title
        Recovery.Phase.FAILED -> R.string.adb_failed
    }

    fun link(s: Tunnel.State): Int = when (s) {
        Tunnel.State.NO_SERVER -> R.string.link_none
        Tunnel.State.OFF -> R.string.link_off
        Tunnel.State.OFFLINE -> R.string.link_offline
        Tunnel.State.UNAPPROVED -> R.string.link_unapproved
        Tunnel.State.CONNECTED -> R.string.link_connected
    }
}
