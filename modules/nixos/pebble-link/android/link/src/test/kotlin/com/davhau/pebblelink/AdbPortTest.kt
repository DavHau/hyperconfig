package com.davhau.pebblelink

import java.net.ServerSocket
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class AdbPortTest {
    /** Listens on every address, as adbd does, and answers each greeting with `answer`. */
    private class Peer(private val answer: String, port: Int = 0, private val pauseMs: Long = 0) : AutoCloseable {
        private val server = ServerSocket(port)
        val port get() = server.localPort
        val greeted = AtomicInteger()

        init {
            thread(isDaemon = true) {
                runCatching {
                    while (true) server.accept().use {
                        val head = it.getInputStream().readNBytes(31)
                        if (String(head, 0, 4) == "CNXN") greeted.incrementAndGet()
                        for (byte in answer.toByteArray()) {
                            Thread.sleep(pauseMs)
                            it.getOutputStream().write(byte.toInt())
                        }
                        if (answer.isEmpty()) it.getInputStream().read()
                    }
                }
            }
        }

        override fun close() = server.close()
    }

    /** Asks these alone: a real adbd (an emulator's, forwarded to this host) may listen on a port between them. */
    private fun finder(vararg peers: Peer): AdbPort {
        val own = peers.map { it.port }
        return AdbPort(own.min()..own.max()) { it in own && AdbPort.inUse(it) }
    }

    /** Below the ports the system hands out, so nobody gets it meanwhile. */
    private fun freePort() = (20000..30000).shuffled().first { !AdbPort.inUse(it) }

    @Test
    fun picksThePortThatDemandsTls() {
        Peer("AUTH").use { classic ->
            Peer("HTTP").use { other ->
                Peer("STLS").use { tls ->
                    assertEquals(tls.port, finder(classic, other, tls).look())
                }
            }
        }
    }

    @Test
    fun leavesOtherAppsAloneAfterAFewGreetings() {
        Peer("HTTP").use { other ->
            val finder = finder(other)
            repeat(6) { assertNull(finder.look()) }
            assertEquals(3, other.greeted.get())
            assertEquals(listOf(other.port), finder.taken)
        }
    }

    @Test
    fun findsAPortThatOpensLater() {
        val port = freePort()
        val finder = AdbPort(port..port)
        assertNull(finder.look())
        assertFalse(AdbPort.inUse(port))
        Peer("STLS", port).use {
            assertTrue(AdbPort.inUse(port))
            assertEquals(port, finder.look())
        }
    }

    @Test
    fun aSlowScanStillGreets() {
        Peer("STLS").use { tls ->
            // Longer than the time for greetings, on any host.
            val slow = AdbPort(IntRange.EMPTY) { port -> Thread.sleep(4500); AdbPort.inUse(port) }
            assertEquals(tls.port, slow.look(hints = listOf(tls.port)))
            assertTrue(slow.scanMs >= 4500)
        }
    }

    @Test
    fun findsAnAnnouncedPortOutsideTheRange() {
        val free = freePort()
        Peer("STLS").use { tls -> assertEquals(tls.port, AdbPort(free..free).look(hints = listOf(tls.port))) }
    }

    @Test
    fun silentAndSlowPeersDoNotHoldItUp() {
        val peers = List(7) { Peer("") } + Peer("STLS", pauseMs = 900)
        Peer("STLS").use { tls ->
            val finder = AdbPort(IntRange.EMPTY)
            val hints = peers.map { it.port } + tls.port
            val times = ArrayList<Long>()
            var found: Int? = null
            while (found == null && times.size < 4) {
                val began = System.nanoTime()
                found = finder.look(hints)
                times += (System.nanoTime() - began) / 1_000_000
            }
            assertEquals(tls.port, found)
            assertTrue(times.all { it < 6500 }, "$times")
        }
        peers.forEach { it.close() }
    }
}
