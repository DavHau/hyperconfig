package com.davhau.pebblelink

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Finds the port of Wireless debugging on this phone itself. Android tells it only to system apps and by
 * mDNS, where the app's search has missed it (README.md, "adb after a restart").
 *
 * A port that cannot be bound is in use. Only those get adb's greeting, a few times at most, as other apps
 * may listen there; adbd's port for Wireless debugging is the one that demands TLS.
 */
internal class AdbPort(private val range: IntRange = EPHEMERAL, private val used: (Int) -> Boolean = ::inUse) {
    private class Refused(val times: Int, val at: Long)

    /** Greeted without success, by port; one that is free again starts anew. */
    private val refused = HashMap<Int, Refused>()

    /** What testing the ports took at the last look. */
    var scanMs = 0L
        private set

    /** Ports in use at the last look. */
    var taken: List<Int> = emptyList()
        private set

    /** One look. It greets for GREET_MS; what it did not get to comes first in the next. `hints` count wherever they are. */
    fun look(hints: Collection<Int> = emptyList()): Int? {
        val began = System.nanoTime()
        taken = (hints.filter { it in 1024..65535 } + range).distinct().filter(used)
        refused.keys.retainAll(taken.toSet())
        val scanned = System.nanoTime()
        scanMs = (scanned - began) / 1_000_000
        val due = taken.filter { port -> refused[port]?.let { it.times < GREETINGS || scanned - it.at > AGAIN_MS * 1_000_000 } ?: true }
        for (port in due.sortedBy { refused[it]?.times ?: 0 }) {
            if (System.nanoTime() - scanned > GREET_MS * 1_000_000) break
            if (demandsTls(port)) return port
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
        private const val CNXN = 0x4e584e43
        private const val STLS = 0x534c5453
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

        fun demandsTls(port: Int): Boolean = try {
            Socket().use {
                val end = System.nanoTime() + ANSWER_MS * 1_000_000L
                it.connect(InetSocketAddress(LOOPBACK, port), ANSWER_MS)
                it.getOutputStream().write(greeting())
                val answer = ByteArray(4)
                var size = 0
                while (size < 4) {
                    // For the answer as a whole, not for each byte.
                    it.soTimeout = ((end - System.nanoTime()) / 1_000_000).toInt().also { left -> if (left <= 0) return false }
                    val more = it.getInputStream().read(answer, size, 4 - size)
                    if (more < 0) return false
                    size += more
                }
                ByteBuffer.wrap(answer).order(ByteOrder.LITTLE_ENDIAN).int == STLS
            }
        } catch (e: IOException) {
            false
        }

        /** adb's first message, without anything signed. */
        private fun greeting(): ByteArray {
            val banner = "host::\u0000".toByteArray()
            return ByteBuffer.allocate(24 + banner.size).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(CNXN).putInt(0x01000001).putInt(1 shl 20).putInt(banner.size).putInt(banner.sumOf { it.toInt() })
                .putInt(CNXN.inv()).put(banner).array()
        }
    }
}
