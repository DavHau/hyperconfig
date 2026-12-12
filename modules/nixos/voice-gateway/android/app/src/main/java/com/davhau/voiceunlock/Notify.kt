package com.davhau.voiceunlock

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri

object Notify {
    private const val CH_REQ = "requests"
    private const val CH_INFO = "info"
    private const val ID_REQ = 1
    private const val ID_INFO = 2

    private fun nm(ctx: Context) = ctx.getSystemService(NotificationManager::class.java)

    fun channels(ctx: Context) {
        nm(ctx).createNotificationChannel(NotificationChannel(CH_REQ, "Unlock requests", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Admin access requests from the voice assistant"
            enableVibration(true)
        })
        nm(ctx).createNotificationChannel(NotificationChannel(CH_INFO, "Status", NotificationManager.IMPORTANCE_DEFAULT))
    }

    /**
     * The request notification. With codeInNotification it carries the
     * one-time code (the Pebble mirrors it, the fallback when the watchapp
     * isn't installed); the lock screen shows a redacted public version.
     */
    fun request(ctx: Context, r: PushRequest, withCode: Boolean) {
        channels(ctx)
        val open = Intent(Intent.ACTION_VIEW, Uri.parse("voiceunlock://approve/${r.rid}"), ctx, ApproveActivity::class.java)
            .putExtra("code", r.code).putExtra("codeExpires", r.codeExpires).putExtra("deviceName", r.deviceName)
        val pi = PendingIntent.getActivity(ctx, 1, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val title = "Admin access for ${r.deviceName}?"
        val text = if (withCode && r.code != null) "Code ${r.code.chunked(3).joinToString(" ")} · tap to approve" else "Tap to approve with your fingerprint"
        val public = Notification.Builder(ctx, CH_REQ).setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("Voice unlock request").setContentText("Unlock the phone to see it").build()
        val n = Notification.Builder(ctx, CH_REQ)
            .setSmallIcon(R.drawable.ic_stat)
            .setContentTitle(title)
            .setContentText(text)
            .setCategory(Notification.CATEGORY_CALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(public)
            .setContentIntent(pi)
            .setFullScreenIntent(pi, true)
            .setAutoCancel(true)
            .setTimeoutAfter(maxOf(5_000L, (if (r.code != null) r.codeExpires else r.expires) * 1000 - System.currentTimeMillis()))
            .build()
        nm(ctx).notify(ID_REQ, n)
    }

    fun done(ctx: Context, rid: String) {
        nm(ctx).cancel(ID_REQ)
        ApproveActivity.finishFor(rid)
    }

    fun endpointChanged(ctx: Context) {
        channels(ctx)
        val pi = PendingIntent.getActivity(ctx, 2, Intent(ctx, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        nm(ctx).notify(ID_INFO, Notification.Builder(ctx, CH_INFO).setSmallIcon(R.drawable.ic_stat)
            .setContentTitle("Voice Unlock: confirm the new push address")
            .setContentText("Open the app and confirm with your fingerprint")
            .setContentIntent(pi).setAutoCancel(true).build())
    }
}
