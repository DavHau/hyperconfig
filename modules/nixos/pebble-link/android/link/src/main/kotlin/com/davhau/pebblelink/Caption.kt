package com.davhau.pebblelink

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * The words of the reply on the watch, from TEXT messages (modules/nixos/voice-sophon/watch.py). Lives as long
 * as the conversation, in memory only. Not thread safe: VoiceRelay holds its lock.
 */
class Caption(private val show: (String?) -> Unit) {
    private val text = StringBuilder()

    fun add(message: ByteArray) {
        if (message.size < 3) return
        if (message[2].toInt() and ANEW != 0) text.clear()
        text.append(String(message, 3, message.size - 3, Charsets.UTF_8))
        if (text.length > MOST) {
            val from = text.length - MOST
            // From a word on; Thai has no spaces
            val word = text.indexOf(" ", from)
            text.delete(0, if (word in from until from + 40) word + 1 else from)
            if (text[0].isLowSurrogate()) text.deleteCharAt(0)
        }
        if (text.isNotBlank()) show(text.trim().toString())
    }

    fun clear() {
        if (text.isEmpty()) return
        text.clear()
        show(null)
    }

    private companion object {
        const val ANEW = 1

        /** What an opened notification shows without cutting off its end, the newest words. */
        const val MOST = 260
    }
}

/**
 * Values on their way to [post], on a thread of its own: only the newest counts, and one every [everyMs] at most
 * (Android drops the updates of a notification above some five a second). null goes at once: the wake lock ends with
 * the conversation.
 */
class Newest<T>(private val everyMs: Long, private val post: (T) -> Unit) {
    private val worker = Executors.newSingleThreadScheduledExecutor { Thread(it, "voice-text").apply { isDaemon = true } }
    private var value: T? = null
    private var queued: ScheduledFuture<*>? = null
    private var last = System.nanoTime() - TimeUnit.MILLISECONDS.toNanos(everyMs)

    /** Never blocks. */
    @Synchronized
    fun set(value: T) {
        this.value = value
        if (queued != null && value != null) return
        queued?.cancel(false)
        val wait = if (value == null) 0 else last + TimeUnit.MILLISECONDS.toNanos(everyMs) - System.nanoTime()
        queued = worker.schedule(::next, maxOf(wait, 0), TimeUnit.NANOSECONDS)
    }

    private fun next() {
        val now = synchronized(this) {
            if (queued == null) return // Its value went with the one before
            queued = null
            last = System.nanoTime()
            @Suppress("UNCHECKED_CAST")
            (value as T).also { value = null }
        }
        post(now)
    }
}

/** The end of [text] that fits a folded notification's one line, whole words if there are any. */
internal fun newest(text: String, most: Int = 38): String {
    if (text.length <= most) return text
    val end = text.takeLast(most)
    val word = end.indexOf(' ')
    return "…" + if (word in 0 until most / 2) end.substring(word + 1) else end.dropWhile { it.isLowSurrogate() }
}

/**
 * The live text on the phone: one notification without sound that changes in place. Of normal importance and in a
 * group of its own, or Android folds it to one line below the others. It is ongoing, and those the
 * notification listener does not send to the watch. PRIVATE: a lock screen set to hide sensitive content shows
 * that there is one, not the words.
 */
class CaptionNotification(private val ctx: Context) {
    private val manager = ctx.getSystemService(NotificationManager::class.java)

    private val posts = Newest(250, ::post)
    private var channel = false

    /** null: gone. Never blocks. */
    fun show(text: String?) = posts.set(text)

    private fun post(text: String?) = try {
        if (text == null) manager.cancel(ID) else manager.notify(ID, build(text))
    } catch (e: RuntimeException) {
        // Never the end of a conversation
        Log.w(TAG, "voice: no notification: ${e.javaClass.simpleName}")
        Unit
    }

    private fun build(text: String): Notification {
        if (!channel) createChannel()
        channel = true
        return Notification.Builder(ctx, CHANNEL)
            .setContentTitle("Assistant")
            .setContentText(newest(text))
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setCategory(Notification.CATEGORY_STATUS)
            .setOnlyAlertOnce(true)
            .setGroup(CHANNEL)
            .setOngoing(true)
            .setLocalOnly(true)
            .setShowWhen(false)
            // Should the process die in a conversation
            .setTimeoutAfter(60_000)
            .build()
    }

    private fun createChannel() =
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "Reply on the watch as text", NotificationManager.IMPORTANCE_DEFAULT).apply {
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                setShowBadge(false)
            },
        )

    private companion object {
        const val ID = 7303
        const val CHANNEL = "voice-text"
    }
}
