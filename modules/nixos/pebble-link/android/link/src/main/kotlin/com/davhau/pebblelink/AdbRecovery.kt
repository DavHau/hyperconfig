package com.davhau.pebblelink

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject

private const val ADB_PORT = 5555
private const val SERVICE = "_adb-tls-connect._tcp"

/** Seen: adbd's port opens within 3 s of the switch. Later than this it gets reported, and the search goes on. */
private const val PORT_SOON_MS = 15_000L

/** Long enough to answer Android's question about a new Wi-Fi network; a yes after the end leaves the port open. */
private const val PORT_WAIT_MS = 120_000L
private const val SERVER_WAIT_MS = 120_000L
private const val MAX_TRIES = 3

/**
 * adb on port 5555 ends with every restart of the phone, and only an adb session can bring it back.
 * This switches Wireless debugging on once the phone is on Wi-Fi and tells the server its address and
 * port; the server opens 5555 again. It acts on events only (Wi-Fi joined, link opened) and tries
 * once per Wi-Fi connection and set of addresses.
 */
class AdbRecovery(
    private val ctx: Context,
    private val scope: CoroutineScope,
    private val online: () -> Boolean,
    private val send: (JSONObject) -> Boolean,
) {
    private val prefs = ctx.getSharedPreferences("pebble-link-adb", Context.MODE_PRIVATE)
    private val running = Mutex()
    @Volatile private var wifi: Network? = null
    @Volatile private var answer: CompletableDeferred<JSONObject>? = null
    private val events = Channel<Unit>(Channel.CONFLATED)
    private var tried: String? = null
    private var tries = 0

    /** Only the adb shell can read the service dump: the server finds it there and knows it has this phone. */
    @Volatile var nonce: String? = null
        private set
    @Volatile private var last = "nothing done since the app started"

    /** What the last attempt saw, for `pebblectl adb-recovery`. */
    @Volatile private var seen = emptyMap<String, Any>()

    /** No port so far: the attempt goes on, but who asked for it gets an answer. */
    @Volatile private var overdue = false
    @Volatile private var searching = false

    private var enabled: Boolean
        get() = prefs.getBoolean("enabled", false)
        set(v) { prefs.edit().putBoolean("enabled", v).commit() }

    /** Wireless debugging is on because of us, also across a restart of the app or the phone. */
    private var ours: Boolean
        get() = prefs.getBoolean("ours", false)
        set(v) { prefs.edit().putBoolean("ours", v).commit() }

    fun start() {
        scope.launch {
            for (e in events) {
                // After a failure the next event gets its chance.
                running.withLock { guarded(force = false) }
            }
        }
        check()
        val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
        ctx.getSystemService(ConnectivityManager::class.java).registerNetworkCallback(
            request,
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    wifi = network
                    check()
                }

                override fun onLost(network: Network) {
                    if (wifi == network) wifi = null
                }
            },
        )
    }

    /** Something changed that may make an attempt possible. */
    fun check() {
        events.trySend(Unit)
    }

    fun onAnswer(msg: JSONObject) {
        if (msg.optString("nonce") == nonce) answer?.complete(msg)
    }

    suspend fun command(a: JSONObject): JSONObject {
        if (a.has("enabled")) {
            enabled = a.getBoolean("enabled")
            check()
        }
        if (a.optBoolean("now")) {
            // Joins an attempt under way: another one would switch Wireless debugging off and on again.
            while (!searching) {
                if (running.tryLock()) {
                    overdue = false
                    scope.launch {
                        try {
                            guarded(force = true)
                        } finally {
                            running.unlock()
                        }
                    }
                    break
                }
                delay(50)
            }
            while (running.isLocked && !overdue) delay(200)
        }
        return state()
    }

    private suspend fun guarded(force: Boolean) {
        try {
            attempt(force)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            report("failed: $e")
        }
    }

    private suspend fun state() = JSONObject()
        .put("enabled", enabled)
        .put("permission", permitted())
        .put("wifi", wifi != null)
        .put("port5555", portOpen())
        .put("wirelessDebugging", global(WIRELESS))
        .put("usbDebugging", global(Settings.Global.ADB_ENABLED))
        .put("last", last)
        .put("seen", JSONObject(seen))

    /** With `running` held. */
    private suspend fun attempt(force: Boolean) {
        // No attempt is under way, so what an earlier one left on (the app or the phone died) goes off.
        if (ours) switchOff()
        if (!enabled && !force) return
        val network = wifi
        if (network == null || !online()) {
            if (force) report("not on Wi-Fi")
            return
        }
        if (portOpen()) {
            if (force) report("port $ADB_PORT is already open")
            return
        }
        val addresses = addresses()
        val key = "$network $addresses"
        if (key != tried) {
            tried = key
            tries = 0
        }
        if (!force && tries >= MAX_TRIES) return
        val lock = ctx.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pebble-link:adb")
        // Asleep, the waits below would stand still and Wireless debugging would stay on.
        lock.acquire(PORT_WAIT_MS + SERVER_WAIT_MS + 20_000)
        seen = emptyMap()
        overdue = false
        searching = true
        try {
            // Only a lost connection to the server is worth another try on the same connection.
            tries = if (recover(addresses)) MAX_TRIES else tries + 1
        } finally {
            searching = false
            if (lock.isHeld) lock.release()
        }
    }

    /** False when the server never answered. */
    private suspend fun recover(addresses: List<String>): Boolean {
        if (!permitted()) return report("the app lacks WRITE_SECURE_SETTINGS")
        if (!global(Settings.Global.DEVELOPMENT_SETTINGS_ENABLED)) return report("developer options are off, leaving them alone")
        if (!global(WIRELESS)) {
            ours = true
            try {
                Settings.Global.putInt(ctx.contentResolver, WIRELESS, 1)
            } catch (e: SecurityException) {
                ours = false
                return report("Android refused to switch Wireless debugging on: ${e.message}")
            }
            if (!global(WIRELESS)) {
                ours = false
                return report("Android did not switch Wireless debugging on")
            }
        }
        val announced = Announced(ctx, scope)
        val mine = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        try {
            val port = tlsPort(announced)
                ?: return report("gave up after ${PORT_WAIT_MS / 1000} s: ${obstacle(announced)}")
            val reply = CompletableDeferred<JSONObject>()
            answer = reply
            nonce = mine
            val message = JSONObject().put("type", "adb").put("nonce", mine).put("port", port).put("addresses", JSONArray(addresses))
            if (!send(message)) {
                report("the connection to the server was gone")
                return false
            }
            val result = withTimeoutOrNull(SERVER_WAIT_MS) { reply.await() }
            if (result == null) {
                report("no answer from the server")
                return false
            }
            return report(if (result.optBoolean("ok")) "port $ADB_PORT is open again" else "server: ${result.optString("text")}")
        } finally {
            nonce = null
            answer = null
            seen = seen + ("mdns" to announced.close(seen["port"]))
            // Also after a failure or when this gets cancelled.
            if (ours) withContext(NonCancellable) { switchOff() }
        }
    }

    /** Back to how it was. With USB debugging off this would stop adb altogether, port 5555 included. */
    private suspend fun switchOff() {
        if (!global(WIRELESS)) {
            ours = false
            return
        }
        if (!global(Settings.Global.ADB_ENABLED) && portOpen()) {
            val note = "; Wireless debugging stays on because USB debugging is off"
            if (!last.endsWith(note)) last += note
            return
        }
        runCatching { Settings.Global.putInt(ctx.contentResolver, WIRELESS, 0) }
            .onSuccess { ours = false }
            .onFailure { Log.w(TAG, "adb: cannot switch Wireless debugging off", it) }
    }

    private fun report(text: String): Boolean {
        Log.i(TAG, "adb: $text")
        last = "${java.time.Instant.now().truncatedTo(java.time.temporal.ChronoUnit.SECONDS)} $text"
        return true
    }

    private fun permitted() =
        ctx.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED

    private fun global(name: String) = Settings.Global.getInt(ctx.contentResolver, name, 0) == 1

    private suspend fun portOpen(port: Int = ADB_PORT) = withContext(Dispatchers.IO) {
        runCatching { Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 1000) } }.isSuccess
    }

    /** Null when none opened in time. */
    private suspend fun tlsPort(announced: Announced): Int? {
        val began = SystemClock.elapsedRealtime()
        val finder = AdbPort()
        suspend fun saw(ms: Long) {
            seen = mapOf("searchedMs" to ms, "scanMs" to finder.scanMs, "portsInUse" to finder.taken.size, "properties" to JSONObject(properties()))
        }
        while (true) {
            val port = withContext(Dispatchers.IO) { finder.look(announced.ports()) }
            val ms = SystemClock.elapsedRealtime() - began
            if (port != null) {
                saw(ms)
                seen = seen + ("port" to port)
                return port
            }
            if (ms > PORT_WAIT_MS) {
                saw(ms)
                return null
            }
            if (ms > PORT_SOON_MS && !overdue) {
                saw(ms)
                report("no port after ${ms / 1000} s, still looking: ${obstacle(announced)}")
                overdue = true
            }
            // Each look takes some computing.
            delay(if (overdue) 3000 else 500)
        }
    }

    /** Why there is no port, as far as an app can tell. */
    private suspend fun obstacle(announced: Announced): String {
        val adbd = properties()["init.svc.adbd"].orEmpty()
        return when {
            !global(WIRELESS) -> "Android switched Wireless debugging off again"
            adbd.isNotEmpty() && adbd != "running" -> "Android's adbd is not running ($adbd)"
            announced.ports().isNotEmpty() -> "Wireless debugging is announced on port ${announced.ports()} but does not answer there"
            else -> "Wireless debugging is on, but no port in ${AdbPort.EPHEMERAL} answers as adb; Android may be asking on its screen whether to allow this Wi-Fi network"
        }
    }

    /** Of adbd, as far as Android lets an app read them; empty: unset or not readable. */
    private suspend fun properties() = withContext(Dispatchers.IO) {
        listOf("init.svc.adbd", "persist.adb.tls_server.enable", "service.adb.tcp.port").associateWith { name ->
            runCatching {
                val p = ProcessBuilder("getprop", name).start()
                if (p.waitFor(2, TimeUnit.SECONDS)) p.inputStream.bufferedReader().use { it.readText().trim() } else "".also { p.destroy() }
            }.getOrDefault("")
        }
    }

    /** On Wi-Fi and in a VPN (the mesh), not on mobile data. */
    private fun addresses(): List<String> {
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        return cm.allNetworks.filter { n ->
            cm.getNetworkCapabilities(n)?.run {
                hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || hasTransport(NetworkCapabilities.TRANSPORT_VPN)
            } == true
        }.flatMap { cm.getLinkProperties(it)?.linkAddresses.orEmpty() }.map { it.address }.filter(::isPrivate)
            .map { it.hostAddress!!.substringBefore('%') }.distinct().sorted().take(8)
    }

    companion object {
        /** Settings.Global.ADB_WIFI_ENABLED, hidden from the SDK. */
        private const val WIRELESS = "adb_wifi_enabled"

        /** LAN and mesh addresses; a public one is nobody's business. */
        fun isPrivate(a: InetAddress) = when (a) {
            is Inet4Address -> a.isSiteLocalAddress
            is Inet6Address -> a.address[0].toInt() and 0xfe == 0xfc
            else -> false
        }
    }
}

/**
 * The announcements of Wireless debugging on this network, as Android shows them to an app. The recovery does
 * not depend on them (see AdbPort).
 */
private class Announced(ctx: Context, scope: CoroutineScope) {
    private class Service(val port: Int, val addresses: List<InetAddress>, val error: Int?) {
        val own = addresses.any { !it.isLoopbackAddress && runCatching { NetworkInterface.getByInetAddress(it) }.getOrNull() != null }
    }

    private val nsd = ctx.getSystemService(NsdManager::class.java)
    private val services = CopyOnWriteArrayList<Service>()
    private val found = Channel<NsdServiceInfo>(Channel.UNLIMITED)
    @Volatile private var state = "starting"
    private val listener = object : NsdManager.DiscoveryListener {
        override fun onServiceFound(info: NsdServiceInfo) { found.trySend(info) }
        override fun onServiceLost(info: NsdServiceInfo) = Unit
        override fun onDiscoveryStarted(type: String) { state = "searching" }
        override fun onDiscoveryStopped(type: String) = Unit
        override fun onStartDiscoveryFailed(type: String, code: Int) { state = "failed: $code" }
        override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
    }
    private val job = scope.launch { for (service in found) services += resolve(service) }

    init {
        runCatching { nsd.discoverServices(SERVICE, NsdManager.PROTOCOL_DNS_SD, listener) }.onFailure { state = "failed: $it" }
    }

    /** Announced for this phone, or for nobody in particular. */
    fun ports() = services.filter { it.error == null && (it.own || it.addresses.isEmpty()) }.map { it.port }

    /** Ends the search. Other people's devices are only counted; `portAmongOthers`: ours, not recognised by its address. */
    fun close(port: Any?): JSONObject {
        job.cancel()
        runCatching { nsd.stopServiceDiscovery(listener) }
        val (failed, resolved) = services.partition { it.error != null }
        val (own, others) = resolved.partition { it.own }
        return JSONObject().put("state", state)
            .put("own", JSONArray(own.map { it.port }))
            .put("others", others.size).put("portAmongOthers", others.any { it.port == port })
            .put("unresolved", JSONArray(failed.map { it.error }))
    }

    private suspend fun resolve(service: NsdServiceInfo): Service {
        val done = CompletableDeferred<Service>()
        val listener = object : NsdManager.ResolveListener {
            override fun onServiceResolved(info: NsdServiceInfo) {
                @Suppress("DEPRECATION")
                val addresses = if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
                done.complete(Service(info.port, addresses, null))
            }

            override fun onResolveFailed(info: NsdServiceInfo, code: Int) { done.complete(Service(0, emptyList(), code)) }
        }
        try {
            @Suppress("DEPRECATION")
            nsd.resolveService(service, listener)
            return withTimeoutOrNull(10_000) { done.await() } ?: Service(0, emptyList(), TIMEOUT)
        } catch (e: IllegalArgumentException) {
            return Service(0, emptyList(), REFUSED)
        } catch (e: SecurityException) {
            return Service(0, emptyList(), REFUSED)
        } finally {
            if (!done.isCompleted && Build.VERSION.SDK_INT >= 34) runCatching { nsd.stopServiceResolution(listener) }
        }
    }

    private companion object {
        /** Not NsdManager's codes. */
        const val TIMEOUT = -1
        const val REFUSED = -2
    }
}
