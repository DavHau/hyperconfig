package com.davhau.pebblelink

import android.content.Context
import android.net.ConnectivityManager
import android.os.PowerManager
import android.util.Log
import io.rebble.libpebblecommon.connection.TALK_ENDPOINT
import io.rebble.libpebblecommon.connection.talkSink
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.SocketFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString

/** What VoiceRelay needs of a connection to the server; its callbacks arrive on any thread. */
interface VoiceWire {
    fun send(message: ByteArray): Boolean
    fun close()

    /** Bytes that have not gone out yet. */
    fun waiting(): Long = 0
}

interface VoiceEvents {
    fun message(data: ByteArray)

    /** The connection is over; refused: the server answered, but not with a conversation. */
    fun over(refused: Boolean)
}

/**
 * The watch's conversation with the voice assistant: passes messages between the watch and the server and
 * keeps nothing. The messages are those of modules/nixos/voice-sophon/watch.py; here only START, STATE and
 * the session number matter, and TEXT, which the phone shows too. It speaks to the watch itself when the server cannot.
 */
class VoiceRelay(
    private val scope: CoroutineScope,
    private val dial: (VoiceEvents) -> VoiceWire,
    private val online: () -> Boolean,
    private val busy: (Boolean) -> Unit = {},
    private val tickMs: Long = 250,
    private val lostMs: Long = 5_000,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
    private val caption: Caption = Caption {},
) {
    private var current: Session? = null

    /** A message from the watch, and how to answer that watch. Never blocks. */
    @Synchronized
    fun fromWatch(data: ByteArray, answer: (ByteArray) -> Boolean) {
        if (data.size < 2) return
        val session = current
        if (data[0] == START) {
            // The watch has given up on whatever ran before.
            session?.end(null)
            Session(data[1], answer).also { current = it }.begin(data)
        } else if (session != null && data[1] == session.number) {
            session.fromWatch(data)
        }
    }

    private inner class Session(val number: Byte, private val answer: (ByteArray) -> Boolean) : VoiceEvents {
        private var wire: VoiceWire? = null
        private var ended = false
        private var reached = false
        private var stopped = false
        private var lastWatch = clock()
        private var lastServer = clock()

        fun begin(start: ByteArray) {
            busy(true)
            // Before dialling: the watch opens its microphone on this, and the first words wait in the socket's queue.
            state(CONNECTING, 0)
            if (!online()) return end(OFFLINE)
            wire = dial(this).also { it.send(start) }
            scope.launch { watchdog() }
        }

        fun fromWatch(data: ByteArray) {
            lastWatch = clock()
            if (data[0] == STOP) stopped = true
            wire?.send(data)
        }

        override fun message(data: ByteArray) = synchronized(this@VoiceRelay) {
            if (ended || data.size < 3 || data.size > MAX_MESSAGE || data[1] != number || data[0] >= 0) return
            reached = true
            lastServer = clock()
            // A full queue to the watch means Bluetooth stands still; the watch notices the silence itself.
            answer(data)
            if (data[0] == TEXT) caption.add(data) else if (data[0] == FLUSH) caption.clear()
            if (data[0] == STATE && data[2] == ENDED) end(null)
        }

        override fun over(refused: Boolean) = synchronized(this@VoiceRelay) {
            end(if (stopped) STOPPED else if (refused) NOT_ALLOWED else if (reached) LOST else if (online()) UNREACHABLE else OFFLINE)
        }

        private suspend fun watchdog() {
            var told = clock()
            while (true) {
                delay(tickMs)
                synchronized(this@VoiceRelay) {
                    if (ended) return
                    val now = clock()
                    if (now - lastServer > (if (reached) lostMs else 2 * lostMs)) return end(if (reached) LOST else UNREACHABLE)
                    // Out of range: the watch ends on its own, and the server when this connection closes.
                    if (now - lastWatch > lostMs + 1_000) return end(LOST)
                    if (!reached && now - told > 2_000) {
                        told = now
                        state(CONNECTING, 0)
                    }
                }
            }
        }

        private fun state(state: Byte, reason: Byte) = answer(byteArrayOf(STATE, number, state, reason))

        /** reason: told to the watch; null: it knows. */
        fun end(reason: Byte?) {
            if (ended) return
            ended = true
            if (current === this) current = null
            caption.clear()
            if (reason != null) state(ENDED, reason)
            wire?.close()
            busy(false)
        }
    }

    companion object {
        const val START: Byte = 0x01
        const val STOP: Byte = 0x03
        const val STATE: Byte = 0x81.toByte()
        const val FLUSH: Byte = 0x83.toByte()
        const val TEXT: Byte = 0x85.toByte()
        const val CONNECTING: Byte = 1
        const val ENDED: Byte = 5
        const val UNREACHABLE: Byte = 5
        const val LOST: Byte = 8
        const val STOPPED: Byte = 10
        const val OFFLINE: Byte = 11
        const val NOT_ALLOWED: Byte = 12
        const val MAX_MESSAGE = 1024
    }
}

object Voice {
    fun start(ctx: Context, scope: CoroutineScope, server: ServerConfig, http: OkHttpClient) {
        val client = promptClient(http)
        val lock = ctx.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pebble-link:voice")
        val connectivity = ctx.getSystemService(ConnectivityManager::class.java)
        val notification = CaptionNotification(ctx)
        // Of a process that died in a conversation
        notification.show(null)
        val relay = VoiceRelay(
            scope,
            dial = { events -> open(client, "${server.base}/v1/voice", events) },
            online = { connectivity.activeNetwork != null },
            busy = { if (it) lock.acquire(20 * 60_000) else if (lock.isHeld) lock.release() },
            caption = Caption(notification::show),
        )
        talkSink = { message, send ->
            if (message.firstOrNull() == VoiceRelay.START) Link.wake()
            relay.fromWatch(message) { data ->
                val n = data.size
                send(byteArrayOf((n shr 8).toByte(), n.toByte(), (TALK_ENDPOINT shr 8).toByte(), TALK_ENDPOINT.toByte()) + data)
            }
        }
    }

    /** For small messages that must not wait for each other. */
    fun promptClient(http: OkHttpClient): OkHttpClient = http.newBuilder()
        .socketFactory(PromptSockets)
        .connectTimeout(8, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .build()

    fun open(client: OkHttpClient, url: String, events: VoiceEvents): VoiceWire {
        val opened = AtomicBoolean()
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) = opened.set(true)

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) = events.message(bytes.toByteArray())

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                events.over(false)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                Log.i(TAG, "${url.substringAfterLast('/')}: ${response?.code ?: t.javaClass.simpleName}")
                events.over(response?.code == 403 || response?.code == 404)
            }
        }
        val socket = client.newWebSocket(Request.Builder().url(url).build(), listener)
        return object : VoiceWire {
            override fun send(message: ByteArray) = socket.send(message.toByteString())
            override fun waiting() = socket.queueSize()
            override fun close() {
                // The last message still goes out; a dead connection is cut. So is one still being dialled: its
                // START would arrive late and end the conversation begun since.
                if (!opened.get() || !socket.close(1000, null)) socket.cancel()
            }
        }
    }

    /** Without Nagle's algorithm, which would hold every other packet of 40 ms of speech for a round trip. */
    private object PromptSockets : SocketFactory() {
        override fun createSocket() = Socket().apply { tcpNoDelay = true }
        override fun createSocket(host: String, port: Int) = Socket(host, port).apply { tcpNoDelay = true }
        override fun createSocket(host: String, port: Int, local: InetAddress, localPort: Int) =
            Socket(host, port, local, localPort).apply { tcpNoDelay = true }
        override fun createSocket(host: InetAddress, port: Int) = Socket(host, port).apply { tcpNoDelay = true }
        override fun createSocket(host: InetAddress, port: Int, local: InetAddress, localPort: Int) =
            Socket(host, port, local, localPort).apply { tcpNoDelay = true }
    }
}
