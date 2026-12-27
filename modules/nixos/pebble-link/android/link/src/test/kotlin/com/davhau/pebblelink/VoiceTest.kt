package com.davhau.pebblelink

import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel

class VoiceTest {
    private class Wire(val events: VoiceEvents) : VoiceWire {
        val sent = CopyOnWriteArrayList<ByteArray>()
        @Volatile var closed = false
        override fun send(message: ByteArray): Boolean = sent.add(message)
        override fun close() { closed = true }
    }

    private val scope = CoroutineScope(Dispatchers.Default)
    private val wires = CopyOnWriteArrayList<Wire>()
    private val watch = CopyOnWriteArrayList<ByteArray>()
    private var online = true
    private var held = 0
    private val relay = VoiceRelay(
        scope, { e -> Wire(e).also { wires += it } }, { online }, { held += if (it) 1 else -1 }, tickMs = 10, lostMs = 300,
    )

    private fun up(vararg b: Int) = relay.fromWatch(bytes(*b)) { watch.add(it) }
    private fun bytes(vararg b: Int) = ByteArray(b.size) { b[it].toByte() }
    private fun last() = watch.last().map { it.toInt() and 0xff }
    private fun waitFor(what: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000
        while (!what()) {
            assertTrue(System.nanoTime() < end, "timed out")
            Thread.sleep(5)
        }
    }

    @AfterTest
    fun stop() = scope.cancel()

    @Test
    fun answersAtOnceAndPassesMessagesUnchanged() {
        up(1, 7, 1, 3, 80)
        assertEquals(listOf(0x81, 7, 1, 0), last())
        up(2, 7, 0, 0, 1, 1, 9)
        up(2, 8, 0, 0, 1, 1, 9) // another session
        assertEquals(2, wires[0].sent.size)
        assertContentEquals(bytes(1, 7, 1, 3, 80), wires[0].sent[0])
        wires[0].events.message(bytes(0x81, 7, 2, 0))
        wires[0].events.message(bytes(0x81, 8, 5, 1)) // another session
        wires[0].events.message(bytes(2, 7, 0, 0)) // not a server's message
        assertEquals(listOf(0x81, 7, 2, 0), last())
        assertEquals(1, held)
        wires[0].events.message(bytes(0x81, 7, 5, 1))
        assertEquals(listOf(0x81, 7, 5, 1), last())
        assertTrue(wires[0].closed)
        assertEquals(0, held)
        val n = watch.size
        wires[0].events.over(false)
        assertEquals(n, watch.size, "nothing after the end")
    }

    @Test
    fun saysWhyThereIsNoConversation() {
        for ((refused, reached, reason) in listOf(Triple(true, false, 12), Triple(false, false, 5), Triple(false, true, 8))) {
            up(1, 7, 1, 3)
            if (reached) wires.last().events.message(bytes(0x81, 7, 2, 0))
            wires.last().events.over(refused)
            assertEquals(listOf(0x81, 7, 5, reason), last())
        }
        online = false
        val n = wires.size
        up(1, 9, 1, 3)
        assertEquals(listOf(0x81, 9, 5, 11), last())
        assertEquals(n, wires.size)
        assertEquals(0, held)
    }

    @Test
    fun silenceOfTheServerEndsIt() {
        up(1, 7, 1, 3)
        wires[0].events.message(bytes(0x81, 7, 2, 0))
        waitFor {
            up(2, 7, 0, 0, 0)
            last() == listOf(0x81, 7, 5, 8)
        }
        assertTrue(wires[0].closed)
    }

    @Test
    fun silenceOfTheWatchEndsIt() {
        up(1, 7, 1, 3)
        waitFor {
            wires[0].events.message(bytes(0x81, 7, 2, 0))
            wires[0].closed
        }
        assertEquals(0, held)
    }

    @Test
    fun aNewStartReplacesTheOldConversation() {
        up(1, 7, 1, 3)
        up(1, 8, 1, 3)
        assertTrue(wires[0].closed)
        wires[0].events.message(bytes(0x81, 7, 2, 0))
        wires[0].events.over(false)
        assertEquals(listOf(0x81, 8, 1, 0), last())
        up(3, 8, 1)
        wires[1].events.over(false)
        assertEquals(listOf(0x81, 8, 5, 10), last())
        assertEquals(0, held)
    }
}
