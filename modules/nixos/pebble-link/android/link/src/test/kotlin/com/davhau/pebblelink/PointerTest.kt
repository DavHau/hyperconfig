package com.davhau.pebblelink

import io.rebble.libpebblecommon.connection.POINTER_APP
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel

class PointerTest {
    private class Wire(val events: VoiceEvents) : VoiceWire {
        val sent = CopyOnWriteArrayList<ByteArray>()
        @Volatile var closed = false
        @Volatile var queue = 0L
        override fun send(message: ByteArray): Boolean = sent.add(message)
        override fun close() { closed = true }
        override fun waiting() = queue
    }

    private val scope = CoroutineScope(Dispatchers.Default)
    private val wires = CopyOnWriteArrayList<Wire>()
    private val watch = CopyOnWriteArrayList<ByteArray>()
    private var online = true
    private var held = 0
    private val relay = PointerRelay(
        scope, { e -> Wire(e).also { wires += it } }, { online }, { held += if (it) 1 else -1 }, tickMs = 10, lostMs = 300,
    )

    private fun bytes(vararg b: Int) = ByteArray(b.size) { b[it].toByte() }
    private fun up(vararg b: Int) = relay.fromWatch(bytes(*b)) { watch.add(it) }
    private fun move(x: Int, session: Int = 7) = up(2, session, 0, 0, 0, 0, x, 0, 9, 0)

    @AfterTest
    fun stop() = scope.cancel()

    @Test
    fun passesBothWaysAndOnlyItsSession() {
        up(1, 7, 1)
        move(5)
        move(5, session = 8)
        assertEquals(2, wires[0].sent.size)
        assertContentEquals(bytes(0x81, 8, 7), watch.single())
        watch.clear()
        wires[0].events.message(bytes(0x81, 7, 2))
        wires[0].events.message(bytes(0x81, 8, 2))
        wires[0].events.message(bytes(2, 7, 2))
        assertEquals(1, watch.size)
        up(6, 7)
        assertTrue(wires[0].closed)
        assertEquals(0, held)
        move(6)
        assertEquals(3, wires[0].sent.size)
        assertContentEquals(bytes(0x81, 7, 7), watch.last())
        up(6, 7)
        assertEquals(2, watch.size, "a goodbye needs no answer")
    }

    @Test
    fun theServersReasonStaysTheLastWord() {
        for (reason in 3..5) {
            up(1, 7, 1)
            wires.last().events.message(bytes(0x81, 7, 1))
            wires.last().events.message(bytes(0x81, 7, reason))
            wires.last().events.over(false)
            assertContentEquals(bytes(0x81, 7, reason), watch.last())
        }
        assertEquals(0, held)
    }

    @Test
    fun oldPositionsAreDroppedButNeverAHideOrAClick() {
        up(1, 7, 1)
        wires[0].queue = 1000
        move(5)
        up(4, 7, 0, 0, 0, 0, 1, 0, 1, 0, 0, 10)
        assertEquals(1, wires[0].sent.size)
        up(2, 7, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff)
        up(3, 7, 0, 0, 0, 0, 1, 1, 0, 1, 0, 0, 0)
        up(6, 7)
        assertEquals(4, wires[0].sent.size)
    }

    @Test
    fun aSilentWatchEndsIt() {
        up(1, 7, 1)
        val end = System.nanoTime() + 5_000_000_000
        while (!wires[0].closed) {
            assertTrue(System.nanoTime() < end, "timed out")
            Thread.sleep(5)
        }
        assertEquals(0, held)
    }

    @Test
    fun failuresAreSaid() {
        for ((refused, up, state) in listOf(Triple(true, true, 8), Triple(false, true, 7), Triple(false, false, 6))) {
            online = true
            up(1, 7, 1)
            online = up
            wires.last().events.over(refused)
            assertContentEquals(bytes(0x81, 7, state), watch.last())
        }
        up(1, 7, 1)
        assertContentEquals(bytes(0x81, 7, 6), watch.last())
        assertEquals(3, wires.size)
        assertEquals(0, held)
    }

    @Test
    fun framesAreTheWatchesOwn() {
        val f = AppMessageFrame.push(9, bytes(1, 2, 3))
        assertContentEquals(POINTER_APP, f.copyOfRange(2, 18))
        val back = AppMessageFrame.parse(f)!!
        assertEquals(9, back.transaction)
        assertContentEquals(bytes(1, 2, 3), back.data)
        assertNull(AppMessageFrame.parse(f.copyOf(f.size - 1)))
        assertNull(AppMessageFrame.parse(f + 0))
        assertNull(AppMessageFrame.parse(bytes(0xff, 9)))
    }
}
