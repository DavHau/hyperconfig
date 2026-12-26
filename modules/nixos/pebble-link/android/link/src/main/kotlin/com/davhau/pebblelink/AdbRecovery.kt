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
import android.provider.Settings
import android.util.Log
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.security.SecureRandom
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

/** Long enough to answer Android's question about a new Wi-Fi network. */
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
                try {
                    attempt(force = false)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // The next event gets its chance.
                    report("failed: $e")
                }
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
        if (a.optBoolean("now")) attempt(force = true)
        return state()
    }

    private suspend fun state() = JSONObject()
        .put("enabled", enabled)
        .put("permission", permitted())
        .put("wifi", wifi != null)
        .put("port5555", portOpen())
        .put("wirelessDebugging", global(WIRELESS))
        .put("usbDebugging", global(Settings.Global.ADB_ENABLED))
        .put("last", last)

    private suspend fun attempt(force: Boolean) = running.withLock {
        // No attempt is under way, so what an earlier one left on (the app or the phone died) goes off.
        if (ours) switchOff()
        if (!enabled && !force) return@withLock
        val network = wifi
        if (network == null || !online()) {
            if (force) report("not on Wi-Fi")
            return@withLock
        }
        if (portOpen()) {
            if (force) report("port $ADB_PORT is already open")
            return@withLock
        }
        val addresses = addresses()
        val key = "$network $addresses"
        if (key != tried) {
            tried = key
            tries = 0
        }
        if (!force && tries >= MAX_TRIES) return@withLock
        val lock = ctx.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pebble-link:adb")
        // Asleep, the waits below would stand still and Wireless debugging would stay on.
        lock.acquire(PORT_WAIT_MS + SERVER_WAIT_MS + 20_000)
        try {
            // Only a lost connection to the server is worth another try on the same connection.
            tries = if (recover(addresses)) MAX_TRIES else tries + 1
        } finally {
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
        val mine = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        try {
            val port = try {
                withTimeoutOrNull(PORT_WAIT_MS) { tlsPort() }
            } catch (e: IOException) {
                return report("cannot look for the port: ${e.message}")
            } ?: return report("Wireless debugging opened no port; Android may be waiting for a yes to this Wi-Fi network")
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
            // Also when the server gave up on this call.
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

    /** The port in this phone's own announcement; other phones on the network announce themselves too. */
    private suspend fun tlsPort(): Int {
        val nsd = ctx.getSystemService(NsdManager::class.java)
        val found = Channel<NsdServiceInfo>(Channel.UNLIMITED)
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) { found.trySend(info) }
            override fun onServiceLost(info: NsdServiceInfo) = Unit
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onStartDiscoveryFailed(type: String, code: Int) { found.close(IOException("discovery failed: $code")) }
            override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
        }
        nsd.discoverServices(SERVICE, NsdManager.PROTOCOL_DNS_SD, listener)
        try {
            while (true) {
                val service = found.receive()
                val info = resolve(nsd, service)
                @Suppress("DEPRECATION")
                val mine = info == null || info.host?.let { NetworkInterface.getByInetAddress(it) } != null
                if (info != null && mine && portOpen(info.port)) return info.port
                if (mine) {
                    // Announced once only: look at it again.
                    delay(1000)
                    found.trySend(service)
                }
            }
        } finally {
            runCatching { nsd.stopServiceDiscovery(listener) }
        }
    }

    private suspend fun resolve(nsd: NsdManager, service: NsdServiceInfo): NsdServiceInfo? {
        val done = CompletableDeferred<NsdServiceInfo?>()
        val listener = object : NsdManager.ResolveListener {
            override fun onServiceResolved(info: NsdServiceInfo) { done.complete(info) }
            override fun onResolveFailed(info: NsdServiceInfo, code: Int) { done.complete(null) }
        }
        @Suppress("DEPRECATION")
        nsd.resolveService(service, listener)
        try {
            return withTimeoutOrNull(10_000) { done.await() }
        } finally {
            if (!done.isCompleted && Build.VERSION.SDK_INT >= 34) runCatching { nsd.stopServiceResolution(listener) }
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
