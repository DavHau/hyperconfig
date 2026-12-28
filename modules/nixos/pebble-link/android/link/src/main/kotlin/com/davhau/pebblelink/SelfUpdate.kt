package com.davhau.pebblelink

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import java.io.File
import java.util.zip.ZipFile
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Installs an update of this app. Android asks nobody when an app updates itself, holds
 * UPDATE_PACKAGES_WITHOUT_USER_ACTION and the update targets a recent SDK (API 31+). The platform
 * enforces our signature and refuses an older versionCode.
 */
object SelfUpdate {
    internal const val INSTALLED = "installed"
    internal const val NEEDS_TAP = "Android wants a confirmation, see the notification on the phone"
    internal var outcome = CompletableDeferred<String>()

    suspend fun install(ctx: Context, apk: File): String {
        val info = ctx.packageManager.getPackageArchiveInfo(apk.path, 0) ?: error("not an APK")
        require(info.packageName == ctx.packageName) { "the APK is ${info.packageName}, not this app" }
        // Everybody's app has our id and signature: Android would take another person's as an update.
        AppHost.check(apk, ServerConfig.load(ctx)?.host)
        outcome = CompletableDeferred()
        val installer = ctx.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(ctx.packageName)
            setSize(apk.length())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
            setInstallReason(PackageManager.INSTALL_REASON_USER)
        }
        val id = installer.createSession(params)
        installer.openSession(id).use { session ->
            session.openWrite("base.apk", 0, apk.length()).use { out ->
                apk.inputStream().use { it.copyTo(out) }
                session.fsync(out)
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
            session.commit(
                PendingIntent.getBroadcast(ctx, id, Intent(ctx, UpdateReceiver::class.java), flags).intentSender,
            )
        }
        // On success Android kills this process before the outcome arrives.
        val result = withTimeoutOrNull(120_000) { outcome.await() } ?: "no answer from the package installer"
        if (result != INSTALLED) {
            // A confirmation the phone is showing needs its session.
            if (result != NEEDS_TAP) runCatching { installer.abandonSession(id) }
            error("not updated: $result")
        }
        return result
    }
}

/** Whose app an APK is: the host in its assets/pebble-link.json. */
internal object AppHost {
    private const val STAMP = "assets/pebble-link.json"
    private const val MAX = 1 shl 16

    fun check(apk: File, own: String?) {
        val host = read(apk)
        require(own != null && host == own) { "the APK belongs to ${host.take(100)}, this app to $own" }
    }

    fun read(apk: File): String = ZipFile(apk).use { zip ->
        val stamp = zip.entries().asSequence().filter { it.name == STAMP }.toList().singleOrNull()
        requireNotNull(stamp) { "not exactly one $STAMP in the APK" }
        val bytes = ByteArray(MAX)
        val size = zip.getInputStream(stamp).use { s ->
            var n = 0
            while (n < MAX) {
                val got = s.read(bytes, n, MAX - n)
                if (got < 0) break
                n += got
            }
            n
        }
        val host = (Json.parseToJsonElement(bytes.decodeToString(0, size)) as? JsonObject)?.get("host") as? JsonPrimitive
        requireNotNull(host?.takeIf { it.isString }?.content) { "no host in the APK's $STAMP" }
    }
}

class UpdateReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val message = when (status) {
            PackageInstaller.STATUS_SUCCESS -> SelfUpdate.INSTALLED
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)?.let { LinkService.askForUpdate(ctx, it) }
                SelfUpdate.NEEDS_TAP
            }
            else -> "${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}"
        }
        Log.i(TAG, "update: $message")
        SelfUpdate.outcome.complete(message)
    }
}
