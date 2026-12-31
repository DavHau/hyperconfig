package com.davhau.phoneadb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.DataInputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread
import org.json.JSONObject

/** The one server this build talks to: assets/phone-adb.json, added to the APK after compilation (modules/nixos/phone-adb/default.nix). */
class ServerConfig(val host: String, val port: Int, val certificates: List<X509Certificate>) {
    companion object {
        fun load(ctx: Context): ServerConfig? = try {
            val o = JSONObject(ctx.assets.open("phone-adb.json").use { it.readBytes().decodeToString() })
            val factory = CertificateFactory.getInstance("X.509")
            val certs = o.getJSONArray("certificates").let { a ->
                (0 until a.length()).map { factory.generateCertificate(ByteArrayInputStream(a.getString(it).toByteArray())) as X509Certificate }
            }
            ServerConfig(o.getString("host"), o.getInt("port"), certs)
        } catch (_: FileNotFoundException) {
            null
        }
    }
}

/** The server answered something else than "go ahead". */
class Refused(val code: Int) : IOException("the server answered $code")

/** A connection to the server that has become a stream of frames: length (4 bytes, big endian), then as many bytes. */
class Framed private constructor(private val socket: SSLSocket, private val input: DataInputStream) : Closeable {
    private val output = socket.outputStream

    fun read(): ByteArray {
        val size = input.readInt()
        if (size !in 0..MAX) throw IOException("a frame of $size bytes")
        return ByteArray(size).also { input.readFully(it) }
    }

    @Synchronized
    fun write(data: ByteArray, size: Int = data.size) {
        output.write(ByteBuffer.allocate(4 + size).putInt(size).put(data, 0, size).array())
        output.flush()
    }

    fun patience(ms: Int) { socket.soTimeout = ms }

    // Not the TLS way of closing, which can block on a dead network.
    override fun close() { runCatching { raw.close() } }

    private lateinit var raw: Socket

    companion object {
        const val MAX = 1 shl 20

        /** dialled: the plain socket, before anything can block on it, so that another thread can close it. */
        fun open(server: ServerConfig, path: String, dialled: (Socket) -> Unit): Framed {
            var last: IOException? = null
            for (address in InetAddress.getAllByName(server.host)) {
                val raw = Socket()
                dialled(raw)
                try {
                    raw.connect(InetSocketAddress(address, server.port), 8000)
                } catch (e: IOException) {
                    raw.close()
                    last = e
                    continue
                }
                try {
                    raw.soTimeout = 15_000
                    raw.tcpNoDelay = true
                    val tls = LinkKey.tls(server.certificates).socketFactory.createSocket(raw, server.host, server.port, true) as SSLSocket
                    tls.enabledProtocols = arrayOf("TLSv1.3")
                    tls.startHandshake()
                    tls.outputStream.run {
                        write("GET $path HTTP/1.1\r\nHost: ${server.host}\r\nConnection: Upgrade\r\nUpgrade: phone-adb\r\n\r\n".toByteArray())
                        flush()
                    }
                    val input = DataInputStream(BufferedInputStream(tls.inputStream, 1 shl 16))
                    val code = line(input).split(' ').getOrNull(1)?.toIntOrNull() ?: throw IOException("not HTTP")
                    if (code != 101) throw Refused(code)
                    while (line(input).isNotEmpty()) Unit
                    return Framed(tls, input).also { it.raw = raw }
                } catch (e: Throwable) {
                    raw.close()
                    throw e
                }
            }
            throw last ?: IOException("no address for ${server.host}")
        }

        private fun line(input: InputStream): String {
            val out = StringBuilder()
            while (true) {
                val c = input.read()
                if (c < 0) throw IOException("the connection ended")
                if (c == '\n'.code) return out.toString().trimEnd('\r')
                if (out.length > 4096) throw IOException("not HTTP")
                out.append(c.toChar())
            }
        }
    }
}

/**
 * One outgoing connection to the server, for status and for "somebody wants adb"; for each such request another one,
 * which carries the bytes to and from 127.0.0.1:5555. The server names no address and no command.
 *
 * The server pings (an incoming packet wakes a sleeping phone, a timer here would not run); this side only notices
 * silence, from the alarm and network changes.
 */
class Tunnel(
    private val ctx: Context,
    /** Not null: port 5555 is known to be adbd's, the same object as long as that adbd lives (Recovery.guard). */
    private val adbd: () -> Any?,
    private val status: () -> JSONObject,
    private val changed: () -> Unit,
) {
    enum class State { NO_SERVER, OFF, OFFLINE, UNAPPROVED, CONNECTED }

    @Volatile var state = State.OFFLINE
        private set
    @Volatile private var on = false
    @Volatile private var control: Framed? = null
    @Volatile private var dialling: Socket? = null
    @Volatile private var lastInbound = 0L
    @Volatile private var network: Network? = null
    @Volatile private var carried = false
    private val poke = ArrayBlockingQueue<Unit>(1)
    private val reporter = Executors.newSingleThreadExecutor()
    private val streams = Semaphore(MAX_STREAMS)
    private val live = HashSet<Closeable>()
    private val startedAt = SystemClock.elapsedRealtime()
    val server = ServerConfig.load(ctx)

    fun start() {
        val server = server ?: return set(State.NO_SERVER)
        watchNetwork()
        thread(name = "tunnel") { loop(server) }
    }

    fun switch(value: Boolean) {
        on = value
        if (!value) cut()
        wake()
    }

    /** The phone's state changed. */
    fun report() {
        // One after the other, each with the state of its own time: the last one to arrive has to be the latest.
        reporter.execute { control?.let { c -> runCatching { c.write(status().put("type", "status").toString().toByteArray()) } } }
    }

    fun onWatchdog() {
        alarm.acquire(30_000)
        if (control != null && SystemClock.elapsedRealtime() - lastInbound > SILENCE_LIMIT_MS) {
            Log.i(TAG, "silent link, reconnecting")
            cut()
        }
        wake()
    }

    /** No waiting for the next attempt. */
    private fun wake() { poke.offer(Unit) }

    private fun cut() {
        control?.close()
        dialling?.let { runCatching { it.close() } }
        dropStreams()
    }

    fun dropStreams() = synchronized(live) { live.toList() }.forEach { runCatching { it.close() } }

    private fun watchNetwork() {
        ctx.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(
            object : ConnectivityManager.NetworkCallback() {
                private var works = false

                override fun onAvailable(n: Network) {
                    if (network != n) cut()
                    network = n
                    carried = true
                    wake()
                }

                // A network that is there but leads nowhere (no signal under a VPN, a login page) begins to work.
                // Android calls a VPN validated in any case, but lists the transports it has underneath.
                override fun onCapabilitiesChanged(n: Network, c: NetworkCapabilities) {
                    carried = !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN) || CARRIERS.any(c::hasTransport)
                    val now = carried && c.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                    if (now && !works) wake()
                    works = now
                }

                override fun onLost(n: Network) {
                    works = false
                    if (network == n) {
                        network = null
                        carried = false
                    }
                    cut()
                }
            },
        )
    }

    private fun loop(server: ServerConfig) {
        val retry = Retry()
        while (true) {
            if (!on) {
                reconnect.release()
                set(State.OFF)
                poke.take()
                continue
            }
            // What asked for this attempt must not shorten the pause after it.
            poke.clear()
            val begin = SystemClock.elapsedRealtime()
            val end = session(server)
            val now = SystemClock.elapsedRealtime()
            val pause = when {
                state == State.UNAPPROVED -> Pause(if (now - startedAt < 15 * 60_000) 15_000L else 300_000L, false)
                end.replaced -> retry.replaced()
                end.openedAt != null -> retry.lost(now - end.openedAt)
                else -> retry.failed(now - begin, carried)
            }
            if (pause.awake) reconnect.acquire(pause.ms + Retry.ATTEMPT_MS + 5_000) else reconnect.release()
            poke.poll(pause.ms, TimeUnit.MILLISECONDS)
        }
    }

    /** openedAt: when the server accepted it; null: it did not. */
    private class End(val openedAt: Long?, val replaced: Boolean = false)

    private fun session(server: ServerConfig): End {
        var openedAt: Long? = null
        var replaced = false
        try {
            Framed.open(server, "/v1/control") { dialling = it }.use { c ->
                // Silence is the alarm's business from here on.
                c.patience(0)
                handling.acquire(5_000)
                reconnect.release()
                lastInbound = SystemClock.elapsedRealtime()
                openedAt = lastInbound
                control = c
                poke.clear()
                if (!on) return End(openedAt)
                report()
                set(State.CONNECTED)
                while (true) {
                    val m = JSONObject(c.read().decodeToString())
                    handling.acquire(5_000)
                    lastInbound = SystemClock.elapsedRealtime()
                    when (m.optString("type")) {
                        "ping" -> c.write("""{"type":"pong"}""".toByteArray())
                        "open" -> stream(server, m.getString("id"))
                        "replaced" -> replaced = true
                    }
                }
            }
        } catch (e: Refused) {
            set(if (e.code == 403) State.UNAPPROVED else State.OFFLINE)
        } catch (e: Exception) {
            Log.i(TAG, "link: ${e.javaClass.simpleName}: ${e.message}")
            set(State.OFFLINE)
        } finally {
            control = null
            dialling = null
        }
        return End(openedAt, replaced)
    }

    private fun stream(server: ServerConfig, id: String) {
        if (!id.matches(Regex("[0-9a-f]{32}")) || !streams.tryAcquire()) return
        thread(name = "stream") {
            val held = ArrayList<Closeable>()
            fun hold(c: Closeable) {
                synchronized(live) { live += c }
                held += c
            }
            try {
                val listener = adbd() ?: throw IOException("port $ADB_PORT is not known to be adbd's")
                val adb = Socket().also(::hold)
                adb.connect(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), ADB_PORT), 3000)
                adb.tcpNoDelay = true
                val far = Framed.open(server, "/v1/stream/$id") { hold(it) }
                hold(far)
                // Another app on this port could pass the agent's login on and use it. That it is the same adbd before and
                // after means that it is adbd's connection; if adbd ended just now, that is known in a moment.
                Thread.sleep(50)
                if (adbd() !== listener) throw IOException("adbd ended")
                if (!on) return@thread
                // The server sends an empty frame when nothing else goes on, and gets one back.
                far.patience(STREAM_SILENCE_MS)
                val up = thread(name = "stream-up") {
                    try {
                        val buffer = ByteArray(1 shl 16)
                        while (true) {
                            val n = adb.getInputStream().read(buffer)
                            if (n < 0) break
                            busy()
                            far.write(buffer, n)
                        }
                    } catch (_: IOException) {
                    } finally {
                        held.toList().forEach { it.close() }
                    }
                }
                try {
                    val out = adb.getOutputStream()
                    while (true) {
                        val data = far.read()
                        if (data.isEmpty()) {
                            far.write(data)
                        } else {
                            busy()
                            out.write(data)
                        }
                    }
                } finally {
                    held.toList().forEach { it.close() }
                    up.join()
                }
            } catch (e: Exception) {
                Log.i(TAG, "stream ended: ${e.message}")
            } finally {
                held.forEach { it.close() }
                synchronized(live) { live -= held.toSet() }
                streams.release()
            }
        }
    }

    /** Bytes flow: stay awake for what follows them. */
    private fun busy() {
        val now = SystemClock.elapsedRealtime()
        if (now - busySince < 2_000) return
        busySince = now
        using.acquire(10_000)
    }

    @Volatile private var busySince = 0L

    private fun set(s: State) {
        if (state == s) return
        state = s
        changed()
    }

    private fun lock(name: String) = ctx.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "phone-adb:$name").apply { setReferenceCounted(false) }

    private val handling = lock("message")
    private val alarm = lock("alarm")
    private val reconnect = lock("reconnect")
    private val using = lock("stream")

    private companion object {
        /** Longer than two of the server's pings (240 s). */
        const val SILENCE_LIMIT_MS = 9 * 60_000L

        /** Longer than two of its empty frames (PING_SECONDS there, too). */
        const val STREAM_SILENCE_MS = 9 * 60_000
        const val MAX_STREAMS = 8
        val CARRIERS = listOf(
            NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_ETHERNET,
            NetworkCapabilities.TRANSPORT_BLUETOOTH, NetworkCapabilities.TRANSPORT_USB,
        )
    }
}
