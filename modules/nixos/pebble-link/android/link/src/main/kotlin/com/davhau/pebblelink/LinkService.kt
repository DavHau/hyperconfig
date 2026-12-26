package com.davhau.pebblelink

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import java.io.FileDescriptor
import java.io.PrintWriter

/** Keeps the process alive and in the foreground class that Doze leaves its network. */
class LinkService : Service() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(ID, notification(this), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(ID, notification(this))
            }
            running = true
        } catch (e: Exception) {
            Log.w(TAG, "cannot run in the foreground", e)
            stopSelf()
        }
        Link.start(this)
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** `adb shell dumpsys activity service <package>/com.davhau.pebblelink.LinkService` */
    override fun dump(fd: FileDescriptor?, writer: PrintWriter, args: Array<out String>?) {
        writer.print(Link.describe())
    }

    companion object {
        private const val ID = 7301
        private const val CHANNEL = "pebble-link"

        @Volatile
        private var running = false

        fun start(ctx: Context) {
            try {
                ctx.startForegroundService(Intent(ctx, LinkService::class.java))
            } catch (e: Exception) {
                // Not allowed from the background without the battery exemption: the watchdog retries.
                Log.w(TAG, "foreground service not allowed now: ${e.message}")
            }
        }

        fun refresh(ctx: Context) {
            if (running) ctx.getSystemService(NotificationManager::class.java).notify(ID, notification(ctx))
        }

        fun askForUpdate(ctx: Context, confirm: Intent) {
            val manager = ctx.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel("update", "Updates", NotificationManager.IMPORTANCE_HIGH))
            val open = PendingIntent.getActivity(
                ctx, 1, confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            manager.notify(
                ID + 1,
                Notification.Builder(ctx, "update").setContentTitle("Pebble Link update").setContentText("Tap to install")
                    .setSmallIcon(android.R.drawable.stat_sys_download_done).setContentIntent(open).setAutoCancel(true).build(),
            )
        }

        private fun notification(ctx: Context): Notification {
            ctx.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "Remote link", NotificationManager.IMPORTANCE_MIN),
            )
            val text = if (Link.refused) {
                "Waiting for approval, key ${DeviceKey.fingerprint().take(16)}"
            } else {
                "Watch managed by the server"
            }
            return Notification.Builder(ctx, CHANNEL)
                .setContentTitle("Pebble Link")
                .setContentText(text)
                .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
                .setOngoing(true)
                .build()
        }
    }
}

class WakeReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        Log.i(TAG, "woken by ${intent.action}")
        LinkService.start(ctx)
        Link.start(ctx)
        if (intent.action == WATCHDOG) Link.onWatchdog()
    }

    companion object {
        const val WATCHDOG = "com.davhau.pebblelink.WATCHDOG"
    }
}

/** Starts the link in every process start, whatever caused it, without a change to upstream's Application. */
class LinkInitProvider : ContentProvider() {
    override fun onCreate(): Boolean {
        val ctx = context ?: return false
        // The onboarding only asks for permissions and an app store account; the store of upstream's Settings().
        ctx.getSharedPreferences("${ctx.packageName}_preferences", Context.MODE_PRIVATE).run {
            if (!contains("shown_onboarding")) {
                edit().putBoolean("shown_onboarding", true).putBoolean("hasSeenWatchOnboarding", true).commit()
            }
        }
        // Providers run before Application.onCreate, which builds the object graph the link needs.
        Handler(Looper.getMainLooper()).post {
            LinkService.start(ctx)
            Link.start(ctx)
        }
        return true
    }

    override fun query(uri: Uri, p: Array<out String>?, s: String?, a: Array<out String>?, o: String?) = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, s: String?, a: Array<out String>?) = 0
    override fun update(uri: Uri, v: ContentValues?, s: String?, a: Array<out String>?) = 0
}
