package com.davhau.pebblelink

import android.content.Context
import android.net.ConnectivityManager
import android.os.PowerManager
import io.rebble.libpebblecommon.connection.APP_MESSAGE_ENDPOINT
import io.rebble.libpebblecommon.connection.pointerSink
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient

/**
 * The watch's TV pointer: passes messages between the watch app and the server and keeps nothing. The messages are
 * those of modules/nixos/tv-remote/pointer/tv_pointer.py. A position that can't go out at once is dropped, never queued:
 * the next one replaces it.
 */
class PointerRelay(
    private val scope: CoroutineScope,
    private val dial: (VoiceEvents) -> VoiceWire,
    private val online: () -> Boolean,
    private val busy: (Boolean) -> Unit = {},
    private val tickMs: Long = 250,
    private val lostMs: Long = 4_000,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    private var current: Session? = null

    /** Never blocks. */
    @Synchronized
    fun fromWatch(data: ByteArray, answer: (ByteArray) -> Unit) {
        if (data.size < 2) return
        val session = current
        if (data[0] == HELLO) {
            session?.end(null)
            Session(data[1], answer).also { current = it }.begin(data)
        } else if (session != null && data[1] == session.number) {
            session.fromWatch(data)
        } else if (data[0] != STOP) {
            // Ended while the watch was out of reach, or this app was restarted: it has to begin anew
            answer(byteArrayOf(STATE, data[1], UNREACHABLE))
        }
    }

    private inner class Session(val number: Byte, private val answer: (ByteArray) -> Unit) : VoiceEvents {
        private var wire: VoiceWire? = null
        private var ended = false
        private var told = false // the server gave a reason for the end that follows
        private var lastWatch = clock()

        fun begin(hello: ByteArray) {
            busy(true)
            if (!online()) return end(OFFLINE)
            wire = dial(this).also { it.send(hello) }
            scope.launch {
                while (true) {
                    delay(tickMs)
                    synchronized(this@PointerRelay) {
                        if (ended) return@launch
                        // Out of range or its app is gone: the arrow must not stay on the TV
                        if (clock() - lastWatch > lostMs) return@launch end(null)
                    }
                }
            }
        }

        fun fromWatch(data: ByteArray) {
            lastWatch = clock()
            val wire = wire ?: return
            val hide = data[0] == MOVE && data.size >= HIDE_AT + 4 && (HIDE_AT until HIDE_AT + 4).all { data[it] == 0xff.toByte() }
            if ((data[0] == MOVE || data[0] == SCROLL) && !hide && wire.waiting() > MAX_WAITING) return
            wire.send(data)
            if (data[0] == STOP) end(null)
        }

        override fun message(data: ByteArray) = synchronized(this@PointerRelay) {
            if (!ended && data.size in 3..MAX_MESSAGE && data[1] == number && data[0] < 0) {
                told = data[0] == STATE && data[2] in SERVER_ENDS
                answer(data)
            }
        }

        override fun over(refused: Boolean) = synchronized(this@PointerRelay) {
            end(if (told) null else if (refused) NOT_ALLOWED else if (online()) UNREACHABLE else OFFLINE)
        }

        /** state: told to the watch; null: it knows. */
        fun end(state: Byte?) {
            if (ended) return
            ended = true
            if (current === this) current = null
            if (state != null) answer(byteArrayOf(STATE, number, state))
            wire?.close()
            busy(false)
        }
    }

    companion object {
        const val HELLO: Byte = 1
        const val MOVE: Byte = 2
        const val SCROLL: Byte = 4
        const val STOP: Byte = 6
        const val STATE: Byte = 0x81.toByte()
        // 1 to 5 are the server's
        val SERVER_ENDS = 3..5 // TV off, gone, refused
        const val OFFLINE: Byte = 6
        const val UNREACHABLE: Byte = 7
        const val NOT_ALLOWED: Byte = 8
        const val HIDE_AT = 6
        const val MAX_WAITING = 40L // about three positions
        const val MAX_MESSAGE = 64
    }
}

object Pointer {
    fun start(ctx: Context, scope: CoroutineScope, server: ServerConfig, http: OkHttpClient) {
        // Without pings a dead path would only show when TCP gives up
        val client = Voice.promptClient(http).newBuilder().pingInterval(2, TimeUnit.SECONDS).build()
        val lock = ctx.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pebble-link:pointer")
        val connectivity = ctx.getSystemService(ConnectivityManager::class.java)
        val relay = PointerRelay(
            scope,
            dial = { events -> Voice.open(client, "${server.base}/v1/pointer", events) },
            online = { connectivity.activeNetwork != null },
            busy = { if (it) lock.acquire(4 * 60 * 60_000L) else if (lock.isHeld) lock.release() },
        )
        var transaction = 0
        pointerSink = { message, send ->
            fun frame(body: ByteArray) = byteArrayOf((body.size shr 8).toByte(), body.size.toByte(), 0, APP_MESSAGE_ENDPOINT.toByte()) + body
            AppMessageFrame.parse(message)?.let { m ->
                // At once: the watch sends its next position only after this
                send(frame(byteArrayOf(AppMessageFrame.ACK, m.transaction)))
                relay.fromWatch(m.data) { data -> send(frame(AppMessageFrame.push((transaction++).toByte(), data))) }
            }
        }
    }
}

/** An app message with one byte array under key 1, from or to the watch app apps/tv-pointer. */
class AppMessageFrame(val transaction: Byte, val data: ByteArray) {
    companion object {
        const val PUSH: Byte = 1
        const val ACK: Byte = 0xff.toByte()
        private const val HEAD = 26

        fun parse(m: ByteArray): AppMessageFrame? {
            if (m.size <= HEAD || m[0] != PUSH || m[18] != 1.toByte() || m[19] != 1.toByte() || (20..23).any { m[it] != 0.toByte() }) return null
            val size = (m[24].toInt() and 0xff) or ((m[25].toInt() and 0xff) shl 8)
            return if (m.size == HEAD + size) AppMessageFrame(m[1], m.copyOfRange(HEAD, m.size)) else null
        }

        fun push(transaction: Byte, data: ByteArray): ByteArray =
            byteArrayOf(PUSH, transaction) + io.rebble.libpebblecommon.connection.POINTER_APP +
                byteArrayOf(1, 1, 0, 0, 0, 0, data.size.toByte(), (data.size shr 8).toByte()) + data
    }
}
