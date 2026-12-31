package com.davhau.phoneadb

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

const val TAG = "PhoneAdb"
const val ADB_PORT = 5555

/** What only the person at the phone can do; `code` goes to the server (NEEDS in server/phone_adbd.py). */
enum class Need(val code: String, val title: Int, val text: Int) {
    PAIRING("not-paired", R.string.need_pairing, R.string.need_pairing_text),
    DEVELOPER("developer-options-off", R.string.need_developer, R.string.need_developer_text),
    WIFI_QUESTION("wifi-not-allowed", R.string.need_wifi_question, R.string.need_wifi_question_text),
    USB("usb-debugging-off", R.string.need_usb, R.string.need_usb_text),
}

/**
 * Port 5555 of adb ends with every restart of the phone, and only an adb session can open it again. This app is
 * paired with the phone's own adbd, so it does that itself: Wireless debugging on, log in on its port, `tcpip 5555`,
 * look whether it is adbd that answers there, Wireless debugging off. It acts on events (start, Wi-Fi joined, a setting
 * changed, adbd ended).
 */
class Recovery(private val ctx: Context, private val changed: () -> Unit, private val adbdEnded: () -> Unit) {
    enum class Phase { OFF, STARTING, OPEN, WORKING, NO_WIFI, NEEDS_PERSON, FAILED }

    private val prefs = ctx.getSharedPreferences("recovery", Context.MODE_PRIVATE)

    /** Everything that touches adbd or its settings happens on this one thread. */
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private val queued = AtomicBoolean()
    private val forced = AtomicBoolean()

    @Volatile var phase = Phase.STARTING
        private set
    @Volatile var need: Need? = null
        private set

    /** The last attempt's result; survives a restart. */
    val lastText: String get() = prefs.getString("lastText", "")!!
    val lastOk: Boolean get() = prefs.getBoolean("lastOk", false)
    val lastTime: Long get() = prefs.getLong("lastTime", 0)

    /** Only adb's shell (and who was given the permission DUMP) can read the service dump, where this is shown: who shows it back is the phone's adbd. */
    @Volatile var nonce: String? = null
        private set

    /** Switched off, but adbd kept its port. */
    @Volatile var stillOpen = false
        private set

    @Volatile private var wifi: Network? = null
    private var triedOn: Network? = null
    private var triedAt = 0L
    private var tries = 0
    private var notBefore = 0L

    /** Android was perhaps not answered, so a yes may still switch Wireless debugging on. Its question ends with a restart of the phone. */
    private var asked: Boolean
        get() = prefs.getInt("askedInBoot", -1) == boot()
        set(v) { prefs.edit().putInt("askedInBoot", if (v) boot() else -1).commit() }

    /** Not null: port 5555 is open, and it is adbd that listens there; the same object as long as that adbd lives. */
    @Volatile var guard: Any? = null
        private set
    val guarded: Boolean get() = guard != null

    val paired: Boolean get() = prefs.getBoolean("paired", false) && permitted()

    var enabled: Boolean
        get() = prefs.getBoolean("enabled", true)
        private set(v) { prefs.edit().putBoolean("enabled", v).commit() }

    /** Wireless debugging is on because of us, also across a restart of the app or the phone. */
    private var ours: Boolean
        get() = prefs.getBoolean("ours", false)
        set(v) { prefs.edit().putBoolean("ours", v).commit() }

    fun start() {
        ctx.getSystemService(ConnectivityManager::class.java).registerNetworkCallback(
            NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(),
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    wifi = network
                    check()
                }

                override fun onLost(network: Network) {
                    if (wifi == network) wifi = null
                    check()
                }
            },
        )
        val observer = object : ContentObserver(null) {
            override fun onChange(self: Boolean) = check()
        }
        for (name in listOf(WIRELESS, Settings.Global.ADB_ENABLED, Settings.Global.DEVELOPMENT_SETTINGS_ENABLED)) {
            ctx.contentResolver.registerContentObserver(Settings.Global.getUriFor(name), false, observer)
        }
        check()
    }

    /** Something changed that may make an attempt possible or needless. now: the person asks, so earlier failures don't count. */
    fun check(now: Boolean = false) {
        if (now) forced.set(true)
        if (queued.compareAndSet(false, true)) {
            worker.execute {
                queued.set(false)
                awake { guarded { attempt(forced.getAndSet(false)) } }
            }
        }
    }

    /** The alarm. Android does not tell when a late yes to its question about the network opened the port. */
    fun onWatchdog() {
        worker.execute {
            val question = need == Need.WIFI_QUESTION
            if (SystemClock.elapsedRealtime() - triedAt > if (question) ASK_AGAIN_MS else AGAIN_MS) tries = 0
            if (question && tries > 0) awake { if (AdbPort().look() != null) check(now = true) } else check()
        }
    }

    /** closed: called once everything is off, or could not be. */
    fun switch(on: Boolean, closed: () -> Unit) {
        enabled = on
        worker.execute {
            awake {
                if (on) {
                    guarded { attempt(true) }
                } else {
                    guarded { close() }
                    stillOpen = AdbPort.greet(ADB_PORT) != null
                    set(Phase.OFF)
                    closed()
                }
            }
        }
    }

    /** With the code from Android's pairing window. */
    fun pair(code: String, done: (Pairing.Result) -> Unit) {
        worker.execute {
            awake {
                val result = try {
                    tryPorts(code)
                } catch (e: Exception) {
                    Log.w(TAG, "pairing", e)
                    Pairing.Result.NOT_HERE
                }
                Log.i(TAG, "pairing: $result")
                done(result)
                if (result == Pairing.Result.PAIRED) {
                    guarded {
                        firstLogin()
                        attempt(true)
                    }
                }
            }
        }
    }

    /** Android tells an app the window's port by mDNS only, which does not work on every phone (AdbPort). */
    private fun tryPorts(code: String): Pairing.Result {
        val finder = AdbPort()
        finder.look(greet = false)
        for (port in finder.taken) {
            val result = Pairing.pair(port, code)
            if (result != Pairing.Result.NOT_HERE) return result
        }
        return Pairing.Result.NOT_HERE
    }

    /** The two things adb's shell has to give this app. Wireless debugging is on, or there was no window to pair in. */
    private fun firstLogin() {
        session(20_000, { enabled }) {
            it.run("shell:pm grant ${ctx.packageName} ${Manifest.permission.WRITE_SECURE_SETTINGS}")
            it.run("shell:cmd deviceidle whitelist +${ctx.packageName}")
        }
        if (!permitted()) throw IOException("Android did not grant the permission for the settings")
        prefs.edit().putBoolean("paired", true).commit()
        // The person switched it on for the pairing only.
        ours = true
    }

    private fun attempt(force: Boolean) {
        if (!enabled) {
            // The late yes, after the app was switched off, or its process ended while it switched itself off.
            if ((asked || ours) && global(WIRELESS)) {
                asked = false
                switchOff()
            }
            return set(Phase.OFF)
        }
        if (!global(Settings.Global.DEVELOPMENT_SETTINGS_ENABLED)) return set(Phase.NEEDS_PERSON, if (paired) Need.DEVELOPER else Need.PAIRING)
        if (!paired) return set(Phase.NEEDS_PERSON, Need.PAIRING)
        if (guarded) {
            if (ours) switchOff()
            return set(Phase.OPEN)
        }
        val network = wifi
        if (network == null) {
            if (ours) switchOff()
            return set(Phase.NO_WIFI)
        }
        if (force || network != triedOn) {
            triedOn = network
            tries = 0
            notBefore = 0
        }
        if (tries >= TRIES) {
            // Nothing goes on, and what an earlier state asked for is done.
            if (phase != Phase.NEEDS_PERSON || need == Need.DEVELOPER) set(Phase.FAILED)
            return
        }
        if (SystemClock.elapsedRealtime() < notBefore) return
        if (tries > 0) {
            // Android asks once per connection; asking again and again would only teach people to say yes. Unless the yes
            // came late: it switches Wireless debugging on.
            if (need == Need.WIFI_QUESTION && !global(WIRELESS)) return
            if (need == Need.PAIRING || need == Need.USB && !global(Settings.Global.ADB_ENABLED)) return
        }
        tries++
        triedAt = SystemClock.elapsedRealtime()
        set(Phase.WORKING)
        reopen()
        set(Phase.OPEN)
    }

    private fun reopen() {
        if (!global(Settings.Global.ADB_ENABLED)) {
            // Without it adbd ends together with Wireless debugging.
            Settings.Global.putInt(ctx.contentResolver, Settings.Global.ADB_ENABLED, 1)
            if (!global(Settings.Global.ADB_ENABLED)) throw Person(Need.USB, "Android does not let USB debugging be switched on")
        }
        // Android forgets a key that was not used for 7 days, this app's and the server's.
        Settings.Global.putLong(ctx.contentResolver, KEY_EXPIRY, 0)
        wireless {
            val question = { set(Phase.NEEDS_PERSON, Need.WIFI_QUESTION) }
            val open = session(PORT_WAIT_MS, { enabled }, question) {
                set(Phase.WORKING)
                hold(it) || run {
                    // adbd restarts, so this session may end before the answer.
                    try {
                        it.run("tcpip:$ADB_PORT")
                    } catch (e: IOException) {
                        Log.i(TAG, "adbd restarts: ${e.message}")
                    }
                    false
                }
            }
            if (open) {
                report(true, "port $ADB_PORT was open")
            } else {
                val end = SystemClock.elapsedRealtime() + RESTART_MS
                while (AdbPort.greet(ADB_PORT) == null) {
                    if (SystemClock.elapsedRealtime() > end) throw IOException("port $ADB_PORT did not open")
                    Thread.sleep(300)
                }
                // "Allow" without "Always" holds for one adbd: Android may ask again for the new one.
                val adbds = session(PORT_WAIT_MS, { enabled }, question) {
                    set(Phase.WORKING)
                    hold(it)
                }
                if (!adbds) throw IOException("another app on this phone uses port $ADB_PORT")
                report(true, "port $ADB_PORT opened again")
            }
        }
    }

    /** With Wireless debugging on, and off again afterwards if it was. */
    private fun wireless(step: () -> Unit) {
        try {
            if (asked || !global(WIRELESS)) {
                ours = true
                Settings.Global.putInt(ctx.contentResolver, WIRELESS, 1)
            }
            step()
            asked = false
        } finally {
            if (ours) switchOff()
        }
    }

    /**
     * An adb session on the port of Wireless debugging with this phone's own adbd. Any app can pose as one there, so
     * the other end has to show what only adb's shell can read; if not, the next port is tried.
     * wanted: false ends the search. question: called when it takes so long that Android is probably asking the person.
     */
    private fun <T> session(limit: Long, wanted: () -> Boolean, question: (() -> Unit)? = null, step: (AdbSession) -> T): T {
        val began = SystemClock.elapsedRealtime()
        val network = wifi
        val finder = AdbPort()
        val failures = HashMap<Int, Int>()
        var seen = false
        var refused = false
        var told = false
        while (true) {
            val port = finder.look(skip = failures.filterValues { it >= PORT_TRIES }.keys)
            val ms = SystemClock.elapsedRealtime() - began
            if (port != null) {
                seen = true
                val session = try {
                    AdbSession.open(port).also { if (!knows(it)) throw IOException("not this phone's adb") }
                } catch (e: NotPaired) {
                    refused = true
                    failures[port] = PORT_TRIES
                    null
                } catch (e: IOException) {
                    Log.i(TAG, "port $port: ${e.message}")
                    failures.merge(port, 1, Int::plus)
                    null
                }
                if (session != null) return session.use(step)
            } else if (refused && ms > PORT_SOON_MS) {
                // Not at once: another app could have refused, and adbd's port may not be open yet.
                throw NotPaired()
            }
            if (!wanted() || wifi != network) {
                asked = !seen
                throw IOException("the switch in the app or the Wi-Fi connection changed meanwhile")
            }
            if (ms > limit) {
                asked = !seen
                if (seen || question == null) throw IOException("no login on Wireless debugging in ${limit / 1000} s")
                throw Person(Need.WIFI_QUESTION, "Wireless debugging opened no port in ${limit / 1000} s: Android was not allowed to use it on this Wi-Fi network")
            }
            if (ms > PORT_SOON_MS && !seen && !told) {
                told = true
                question?.invoke()
            }
            Thread.sleep(if (told) 2000 else 500)
        }
    }

    private fun knows(session: AdbSession): Boolean {
        val mine = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        nonce = mine
        try {
            return "nonce: $mine" in session.run("shell:dumpsys activity service ${ctx.packageName}/.LinkService")
        } finally {
            nonce = null
        }
    }

    /** False: nobody listens on 5555, or it is not adbd. */
    private fun hold(session: AdbSession): Boolean {
        val socket = try {
            Socket().apply { connect(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), ADB_PORT), 1000) }
        } catch (e: IOException) {
            return false
        }
        var held = false
        try {
            repeat(10) {
                val uid = Owner.uid(session.run("shell:cat /proc/net/tcp /proc/net/tcp6"), ADB_PORT, socket.localPort)
                if (uid == SHELL_UID) {
                    held = true
                    Guard(socket).start()
                    return true
                }
                if (uid != null && uid != 0) Log.w(TAG, "port $ADB_PORT belongs to uid $uid")
                Thread.sleep(200)
            }
            return false
        } finally {
            if (!held) socket.close()
        }
    }

    /**
     * An idle connection to port 5555 whose far end is adbd's, as adb's shell has seen. While it lives, that adbd does,
     * and nobody else can listen there. When it ends, the port may be anybody's: the tunnel stops until it is checked again.
     */
    private inner class Guard(private val socket: Socket) {
        private val since = SystemClock.elapsedRealtime()

        fun start() {
            guard = this
            thread(name = "guard") {
                runCatching { socket.getInputStream().read() }
                if (guard === this) guard = null
                adbdEnded()
                runCatching { socket.close() }
                Log.i(TAG, "adbd ended")
                worker.execute {
                    // One that keeps ending is not reopened for ever.
                    val now = SystemClock.elapsedRealtime()
                    if (now - since > 60_000) tries = 0 else notBefore = now + 10_000
                    if (enabled && phase == Phase.OPEN) set(Phase.WORKING)
                }
                check()
                worker.schedule({ check() }, 11, TimeUnit.SECONDS)
            }
        }
    }

    /** `adb usb`: adbd restarts without port 5555. Without Wi-Fi there is no way to tell it. */
    private fun close() {
        if (!paired || wifi == null || AdbPort.greet(ADB_PORT) == null) {
            if (ours) switchOff()
            return
        }
        wireless { session(PORT_SOON_MS, { !enabled }) { runCatching { it.run("usb:") } } }
        // It is closed for a moment in any case, while adbd restarts. One that finds no USB opens it again.
        val end = SystemClock.elapsedRealtime() + RESTART_MS
        var closed = 0
        while (closed < 10) {
            closed = if (AdbPort.greet(ADB_PORT) == null) closed + 1 else 0
            if (SystemClock.elapsedRealtime() > end) throw IOException("port $ADB_PORT did not close")
            Thread.sleep(500)
        }
        report(true, "port $ADB_PORT closed, as switched off in the app")
    }

    /** Back to how it was. With USB debugging off this would end adb altogether, 5555 included. */
    private fun switchOff() {
        if (global(WIRELESS)) {
            if (!global(Settings.Global.ADB_ENABLED) && guarded) return
            try {
                Settings.Global.putInt(ctx.contentResolver, WIRELESS, 0)
            } catch (e: SecurityException) {
                Log.w(TAG, "cannot switch Wireless debugging off", e)
                return
            }
        }
        ours = false
    }

    private class Person(val need: Need, text: String) : IOException(text)

    private fun guarded(step: () -> Unit) {
        try {
            step()
        } catch (e: NotPaired) {
            // Not written down: another app could have refused in adbd's place, and the next Wi-Fi connection tries again.
            report(false, e.message!!)
            set(Phase.NEEDS_PERSON, Need.PAIRING)
        } catch (e: Person) {
            report(false, e.message!!)
            set(Phase.NEEDS_PERSON, e.need)
        } catch (e: Exception) {
            Log.w(TAG, "recovery", e)
            report(false, e.message ?: e.javaClass.simpleName)
            set(Phase.FAILED)
            if (tries in 1..<TRIES) {
                // Our own switching of settings is an event too, and must not start the next attempt at once.
                notBefore = SystemClock.elapsedRealtime() + RETRY_S[tries - 1] * 1000
                worker.schedule({ check() }, RETRY_S[tries - 1] + 1, TimeUnit.SECONDS)
            }
        }
    }

    private fun set(p: Phase, n: Need? = null) {
        if (phase == p && need == n) return
        phase = p
        need = n
        Log.i(TAG, "adb: $p ${n?.code ?: ""}")
        changed()
    }

    private fun report(ok: Boolean, text: String) {
        Log.i(TAG, "adb: $text")
        prefs.edit().putBoolean("lastOk", ok).putString("lastText", text).putLong("lastTime", System.currentTimeMillis() / 1000).commit()
        changed()
    }

    /** Asleep, the waits would stand still and Wireless debugging would stay on. */
    private fun awake(step: () -> Unit) {
        val lock = ctx.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "phone-adb:recovery")
        lock.acquire(2 * PORT_WAIT_MS + 60_000)
        try {
            step()
        } catch (e: Exception) {
            Log.e(TAG, "recovery", e)
        } finally {
            if (lock.isHeld) lock.release()
        }
    }

    private fun boot() = Settings.Global.getInt(ctx.contentResolver, Settings.Global.BOOT_COUNT, 0)
    private fun permitted() = ctx.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED
    private fun global(name: String) = Settings.Global.getInt(ctx.contentResolver, name, 0) == 1

    private companion object {
        /** Settings.Global.ADB_WIFI_ENABLED and ADB_ALLOWED_CONNECTION_TIME, hidden from the SDK. */
        const val WIRELESS = "adb_wifi_enabled"
        const val KEY_EXPIRY = "adb_allowed_connection_time"

        /** Seen: the port opens within 3 s of the switch. */
        const val PORT_SOON_MS = 12_000L

        /** Long enough to answer Android's question about a new Wi-Fi network. */
        const val PORT_WAIT_MS = 120_000L
        const val RESTART_MS = 20_000L

        /** adbd's own: Process.SHELL_UID. */
        const val SHELL_UID = 2000

        /** Failed logins on one port before it counts as another app's. */
        const val PORT_TRIES = 3

        /** After the tries of one Wi-Fi connection: one round an hour. */
        const val AGAIN_MS = 3_600_000L

        /** The same where each round makes Android ask the person. */
        const val ASK_AGAIN_MS = 24 * 3_600_000L

        /** Per Wi-Fi connection. */
        const val TRIES = 4
        val RETRY_S = longArrayOf(20, 120, 600)
    }
}
