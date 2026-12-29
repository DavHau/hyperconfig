package com.davhau.pebblelink

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.RestrictionsManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.asRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject

const val TAG = "PebbleLink"
private const val PROTOCOL = 1

/** Longer than two server pings (240 s): silence beyond it means the socket is dead. */
private const val SILENCE_LIMIT_MS = 9 * 60_000L
private const val WATCHDOG_MS = 10 * 60_000L
private val CARRIERS = listOf(
    NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_ETHERNET,
    NetworkCapabilities.TRANSPORT_BLUETOOTH, NetworkCapabilities.TRANSPORT_USB,
)

/**
 * The connection loop. The server pings (an incoming packet wakes a sleeping phone, a timer here
 * would not run); this side only notices silence, from the watchdog alarm and network changes.
 */
object Link {
    @Volatile var state: String = "starting"
        private set
    @Volatile var refused = false
        private set
    @Volatile private var lastInbound = 0L
    @Volatile private var socket: WebSocket? = null
    @Volatile private var network: Network? = null

    /** There is a network, and not only a VPN with nothing underneath. */
    @Volatile private var carried = false
    private val instance = UUID.randomUUID().toString()
    private val startedAt = SystemClock.elapsedRealtime()
    private val poke = Channel<Unit>(Channel.CONFLATED)
    private var started = false
    private lateinit var app: Context
    private lateinit var http: OkHttpClient
    private lateinit var server: ServerConfig
    private lateinit var commands: Commands
    lateinit var adb: AdbRecovery
        private set
    private val ledger = Ledger()
    val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.Default + CoroutineExceptionHandler { _, e -> Log.e(TAG, "link", e) },
    )

    @Synchronized
    fun start(ctx: Context) {
        if (started) return
        started = true
        app = ctx.applicationContext
        val config = ServerConfig.load(app)
        if (config == null) {
            state = "no server configured in this build"
            return
        }
        server = config
        http = httpClient(config)
        commands = Commands(app, this)
        adb = AdbRecovery(app, scope, { state == "connected" }) { socket?.send(it.toString()) ?: false }
        Voice.start(app, scope, config, http)
        Pointer.start(app, scope, config, http)
        app.cacheDir.resolve("link").deleteRecursively()
        watchNetwork()
        adb.start()
        scheduleWatchdog(app)
        scope.launch { loop() }
        scope.launch { commands.connectSingleBondedWatch() }
    }

    fun describe(): String = buildString {
        appendLine("state: $state")
        if (::server.isInitialized) {
            appendLine("server: ${server.base}")
            appendLine("key: ${DeviceKey.fingerprint()}")
        }
        if (::adb.isInitialized) adb.nonce?.let { appendLine("adb nonce: $it") }
        if (lastInbound > 0) appendLine("last message: ${(SystemClock.elapsedRealtime() - lastInbound) / 1000} s ago")
    }

    /** The watchdog alarm: also the retry clock while the phone sleeps and coroutine delays stand still. */
    fun onWatchdog() {
        // Before anything else: once the receiver returns, the CPU may sleep in the middle of a reconnect.
        // A lock of its own: a message would shorten the other one.
        alarm.acquire(30_000)
        scheduleWatchdog(app)
        val s = socket
        if (s != null && SystemClock.elapsedRealtime() - lastInbound > SILENCE_LIMIT_MS) {
            Log.i(TAG, "silent link, reconnecting")
            s.cancel()
        }
        wake()
        scope.launch { commands.processHrv() }
    }

    private fun watchNetwork() {
        app.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(
            object : ConnectivityManager.NetworkCallback() {
                private var works = false

                override fun onAvailable(n: Network) {
                    if (network != n) socket?.cancel()
                    network = n
                    carried = true
                    poke.trySend(Unit)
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
                    socket?.cancel()
                }
            },
        )
    }

    /** Someone needs the server now: no waiting for the next attempt. */
    fun wake() {
        if (state != "connected") poke.trySend(Unit)
    }

    private suspend fun loop() {
        val retry = Retry()
        val awake = wakeLock("reconnect")
        while (true) {
            // One attempt per wake-up is already pending in the channel at most; start clean.
            poke.tryReceive()
            val begin = SystemClock.elapsedRealtime()
            val end = session {
                awake.release()
                // What asked for this attempt must not shorten the first pause after the next loss.
                poke.tryReceive()
            }
            val now = SystemClock.elapsedRealtime()
            val pause = when {
                refused -> Pause(if (now - startedAt < 15 * 60_000) 15_000L else 300_000L, false)
                end.replaced -> retry.replaced()
                end.openedAt != null -> retry.lost(now - end.openedAt)
                else -> retry.failed(now - begin, carried)
            }
            if (pause.awake) awake.acquire(pause.ms + Retry.ATTEMPT_MS + 5_000) else awake.release()
            withTimeoutOrNull(pause.ms) { poke.receive() }
        }
    }

    /** openedAt: when the server accepted it; null: it did not. */
    private class End(val openedAt: Long?, val replaced: Boolean)

    /** One WebSocket from connect to close. */
    private suspend fun session(onConnected: () -> Unit): End {
        val answered = CompletableDeferred<Unit>()
        val closed = CompletableDeferred<Unit>()
        var openedAt: Long? = null
        var replaced = false
        state = "connecting"
        // A new attempt gets its own time before the watchdog calls it dead.
        lastInbound = SystemClock.elapsedRealtime()
        val request = Request.Builder().url("${server.base}/v1/link")
            .apply { enrollToken()?.let { header("X-Enroll-Token", it) } }.build()
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                // Awake until the hello is out. Before it is sent: its failure may start the next attempt, with a new lock.
                hold(5_000)
                onConnected()
                refused = false
                lastInbound = SystemClock.elapsedRealtime()
                openedAt = lastInbound
                state = "connected"
                webSocket.send(hello().toString())
                LinkService.refresh(app)
                adb.check()
                answered.complete(Unit)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                lastInbound = SystemClock.elapsedRealtime()
                hold(5_000)
                handle(webSocket, JSONObject(text))
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                if (code == 4001) replaced = true
                webSocket.close(1000, null)
                closed.complete(Unit)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                closed.complete(Unit)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                refused = response?.code == 403
                state = if (refused) "waiting for approval" else "offline: ${t.message}"
                closed.complete(Unit)
                answered.complete(Unit)
            }
        }
        val s = http.newBuilder().connectTimeout(8, TimeUnit.SECONDS).readTimeout(0, TimeUnit.SECONDS).build()
            .newWebSocket(request, listener)
        socket = s
        try {
            // A server that is just starting may take the connection and say nothing.
            if (withTimeoutOrNull(Retry.ATTEMPT_MS) { answered.await() } == null) s.cancel()
            closed.await()
        } finally {
            socket = null
            s.cancel()
        }
        if (openedAt != null) state = "disconnected"
        LinkService.refresh(app)
        return End(openedAt, replaced)
    }

    /**
     * Tells the server whose phone this key belongs to, before it is approved; sent as long as it is set. Only the
     * phone's device manager can set it (README.md, "Installing on a phone"), so a copy of this public app elsewhere has none.
     */
    private fun enrollToken(): String? = app.getSystemService(RestrictionsManager::class.java)
        ?.applicationRestrictions?.getString("enrollToken")?.takeIf { it.matches(Regex("[0-9a-f]{64}")) }

    private fun hello() = JSONObject()
        .put("type", "hello")
        .put("protocol", PROTOCOL)
        .put("instance", instance)
        .put("phone", commands.phoneInfo())

    private fun handle(ws: WebSocket, msg: JSONObject) {
        when (msg.optString("type")) {
            "ping" -> ws.send("""{"type":"pong"}""")
            "adb-done" -> adb.onAnswer(msg)
            "call" -> {
                val id = msg.getString("id")
                ws.send(JSONObject().put("type", "ack").put("id", id).toString())
                // The server repeats a call after a reconnect; it must not run twice.
                val entry = ledger.enter(id)
                if (!entry.first) {
                    entry.result?.let { reply(it) }
                    return
                }
                scope.launch {
                    val lock = wakeLock("call")
                    lock.acquire(msg.optLong("timeout", 600) * 1000 + 60_000)
                    try {
                        val result = run(msg)
                        ledger.finish(id, result)
                        reply(result)
                    } finally {
                        if (lock.isHeld) lock.release()
                    }
                }
            }
        }
    }

    private suspend fun run(msg: JSONObject): JSONObject {
        val out = JSONObject().put("type", "result").put("id", msg.getString("id"))
        return try {
            val progress = { text: String ->
                reply(JSONObject().put("type", "progress").put("id", msg.getString("id")).put("text", text))
            }
            // Nothing may hold the watch's transfer channel after the server has given up.
            val value = withTimeout(msg.optLong("timeout", 600) * 1000) {
                commands.run(msg.getString("cmd"), msg.optJSONObject("args") ?: JSONObject(), progress)
            }
            out.put("ok", true).put("result", value)
        } catch (e: Throwable) {
            Log.w(TAG, "call ${msg.optString("cmd")} failed", e)
            out.put("ok", false).put("error", e.message ?: e.javaClass.simpleName)
        }
    }

    /** On whatever socket is current: a result that misses one is repeated from the ledger. */
    private fun reply(msg: JSONObject) {
        socket?.send(msg.toString())
    }

    fun download(blob: JSONObject, limit: Long): File {
        val size = blob.getLong("size")
        require(size in 1..limit) { "file too large: $size bytes" }
        val file = tempFile()
        val request = Request.Builder().url("${server.base}/v1/blob/${blob.getString("id")}").build()
        http.newCall(request).execute().use { r ->
            check(r.isSuccessful) { "download failed: HTTP ${r.code}" }
            file.outputStream().use { out -> r.body.byteStream().copyToLimited(out, size) }
        }
        val digest = file.sha256()
        if (digest != blob.getString("sha256")) {
            file.delete()
            error("download corrupted: SHA-256 differs")
        }
        return file
    }

    fun upload(file: File, name: String): JSONObject {
        val request = Request.Builder().url("${server.base}/v1/blob")
            .post(file.asRequestBody("application/octet-stream".toMediaType())).build()
        return http.newCall(request).execute().use { r ->
            check(r.isSuccessful) { "upload failed: HTTP ${r.code}" }
            val stored = JSONObject(r.body.string())
            check(stored.getString("sha256") == file.sha256()) { "upload corrupted" }
            stored.put("name", name)
        }
    }

    fun tempFile(): File = app.cacheDir.resolve("link").run {
        mkdirs()
        resolve(UUID.randomUUID().toString())
    }

    private fun wakeLock(name: String) = app.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pebble-link:$name").apply { setReferenceCounted(false) }

    private val handling by lazy { wakeLock("message") }
    private val alarm by lazy { wakeLock("watchdog") }
    private fun hold(ms: Long) = handling.acquire(ms)

    private fun scheduleWatchdog(ctx: Context) {
        val intent = PendingIntent.getBroadcast(
            ctx, 0, Intent(ctx, WakeReceiver::class.java).setAction(WakeReceiver.WATCHDOG),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        ctx.getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(
            AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + WATCHDOG_MS, intent,
        )
    }
}

/** Calls seen by this process, so a repeated one returns its first result. */
class Ledger(private val keep: Int = 64) {
    class Entry(val first: Boolean, val result: JSONObject?)

    private val results = object : LinkedHashMap<String, JSONObject?>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, JSONObject?>) = size > keep
    }

    @Synchronized
    fun enter(id: String): Entry {
        if (id in results) return Entry(false, results[id])
        results[id] = null
        return Entry(true, null)
    }

    @Synchronized
    fun finish(id: String, result: JSONObject) {
        results[id] = result
    }
}

fun java.io.InputStream.copyToLimited(out: java.io.OutputStream, limit: Long) {
    val buffer = ByteArray(64 * 1024)
    var total = 0L
    while (true) {
        val n = read(buffer)
        if (n < 0) return
        total += n
        check(total <= limit) { "more data than announced" }
        out.write(buffer, 0, n)
    }
}

fun File.sha256(): String {
    val digest = java.security.MessageDigest.getInstance("SHA-256")
    inputStream().use { input ->
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            digest.update(buffer, 0, n)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}
