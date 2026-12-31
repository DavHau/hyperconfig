package com.davhau.phoneadb

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Finds the port of Wireless debugging on this phone itself. Android tells it only to system apps and by mDNS, where
 * an app's search has missed it on a real phone (modules/nixos/pebble-link/README.md, "adb after a restart", where
 * this code comes from).
 *
 * A port that cannot be bound is in use. Only those get adb's greeting, a few times at most, as other apps
 * may listen there; adbd's port for Wireless debugging is the one that demands TLS.
 */
class AdbPort(private val range: IntRange = EPHEMERAL, private val used: (Int) -> Boolean = ::inUse) {
    private class Refused(val times: Int, val at: Long)

    /** Greeted without success, by port; one that is free again starts anew. */
    private val refused = HashMap<Int, Refused>()

    /** Ports in use at the last look. */
    var taken: List<Int> = emptyList()
        private set

    /** One look. It greets for GREET_MS; what it did not get to comes first in the next. skip: ports that turned out not to be it. */
    fun look(greet: Boolean = true, skip: Set<Int> = emptySet()): Int? {
        taken = range.filter(used)
        if (!greet) return null
        refused.keys.retainAll(taken.toSet())
        val scanned = System.nanoTime()
        val due = (taken - skip).filter { port -> refused[port]?.let { it.times < GREETINGS || scanned - it.at > AGAIN_MS * 1_000_000 } ?: true }
        for (port in due.sortedBy { refused[it]?.times ?: 0 }) {
            if (System.nanoTime() - scanned > GREET_MS * 1_000_000) break
            if (greet(port) == AdbSession.STLS) return port
            refused[port] = Refused((refused[port]?.times ?: 0) + 1, System.nanoTime())
        }
        return null
    }

    companion object {
        /** Linux' default for ports it chooses itself, as adbd lets it. */
        val EPHEMERAL = 32768..60999

        /** More than one: a busy phone may answer late. */
        private const val GREETINGS = 3
        private const val ANSWER_MS = 1000
        private const val GREET_MS = 4000L

        /** After those, one now and then: adbd itself could have been the late one. */
        private const val AGAIN_MS = 15_000L
        private val LOOPBACK: InetAddress = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))

        fun inUse(port: Int): Boolean = Socket().use {
            // Or the remains of adbd's own closed connections would count too.
            it.reuseAddress = true
            try {
                it.bind(InetSocketAddress(LOOPBACK, port))
                false
            } catch (e: IOException) {
                true
            }
        }

        /** The command that answers adb's first message, which has nothing signed in it; null: no answer in time. */
        fun greet(port: Int): Int? = try {
            Socket().use {
                val end = System.nanoTime() + ANSWER_MS * 1_000_000L
                it.connect(InetSocketAddress(LOOPBACK, port), ANSWER_MS)
                it.getOutputStream().write(AdbSession.message(AdbSession.CNXN, 0x01000001, 1 shl 18, "host::\u0000".toByteArray()))
                val answer = ByteArray(4)
                var size = 0
                while (size < 4) {
                    // For the answer as a whole, not for each byte.
                    it.soTimeout = ((end - System.nanoTime()) / 1_000_000).toInt().also { left -> if (left <= 0) return null }
                    val more = it.getInputStream().read(answer, size, 4 - size)
                    if (more < 0) return null
                    size += more
                }
                ByteBuffer.wrap(answer).order(ByteOrder.LITTLE_ENDIAN).int
            }
        } catch (e: IOException) {
            null
        }
    }
}
