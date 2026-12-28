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
    private val shown = CopyOnWriteArrayList<String?>()
    private val relay = VoiceRelay(
        scope, { e -> Wire(e).also { wires += it } }, { online }, { held += if (it) 1 else -1 }, tickMs = 10, lostMs = 300,
        caption = Caption { shown += it },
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

    private fun text(flags: Int, words: String) =
        wires.last().events.message(byteArrayOf(0x85.toByte(), 7, flags.toByte()) + words.encodeToByteArray())

    @Test
    fun showsTheWordsUntilTheConversationEnds() {
        up(1, 7, 1, 7)
        text(1, "Größe ")
        assertEquals("Größe", shown.last())
        assertEquals(0x85, last()[0], "the watch gets them too")
        text(0, "50 €. ")
        text(0, "สวัสดี")
        assertEquals("Größe 50 €. สวัสดี", shown.last())
        text(1, "Next")
        assertEquals("Next", shown.last())
        wires[0].events.message(bytes(0x83, 7, 1)) // interrupted
        assertEquals(null, shown.last())
        text(1, "Bye")
        wires[0].events.message(bytes(0x81, 7, 5, 1))
        assertEquals(null, shown.last())
        val n = shown.size
        text(1, "late")
        assertEquals(n, shown.size)
    }

    @Test
    fun theWordsGoHoweverTheConversationEnds() {
        val ends = listOf<() -> Unit>({ wires.last().events.over(false) }, { up(1, 8, 1, 7) }, { waitFor { shown.last() == null } })
        for (end in ends) {
            up(1, 7, 1, 7)
            text(1, "private")
            assertEquals("private", shown.last())
            end()
            assertEquals(null, shown.last())
        }
    }

    @Test
    fun aLongReplyKeepsItsEnd() {
        up(1, 7, 1, 7)
        text(1, "")
        assertTrue(shown.isEmpty())
        repeat(200) { text(0, "word$it ") }
        val last = shown.last()!!
        assertTrue(last.length <= 260 && last.endsWith("word198 word199") && last.startsWith("word"), last)
        repeat(300) { text(0, "กข") }
        assertTrue(shown.last()!!.length <= 260)
    }

    @Test
    fun onlyTheNewestValueIsPostedAndTheLastOneAlways() {
        val posted = CopyOnWriteArrayList<String?>()
        val gate = java.util.concurrent.CountDownLatch(1)
        val newest = Newest<String?>(30) { gate.await(); posted += it }
        newest.set("first")
        Thread.sleep(20)
        repeat(50) { newest.set("word$it") } // does not wait for the slow one
        newest.set(null)
        gate.countDown()
        waitFor { posted.size == 2 }
        Thread.sleep(80)
        assertEquals(listOf("first", null), posted.toList())
        newest.set("again")
        waitFor { posted.last() == "again" }
    }

    @Test
    fun theEndDoesNotWait() {
        val posted = CopyOnWriteArrayList<String?>()
        val newest = Newest<String?>(60_000) { posted += it }
        newest.set("first")
        waitFor { posted.size == 1 }
        newest.set("second") // in a minute
        newest.set(null)
        waitFor { posted.toList() == listOf("first", null) }
    }

    @Test
    fun aFoldedNotificationShowsTheNewestWords() {
        assertEquals("Sunny, 31 degrees.", newest("Sunny, 31 degrees."))
        val line = newest("Tomorrow it will be mostly sunny with some showers in the afternoon.")
        assertTrue(line.startsWith("…") && line.endsWith("showers in the afternoon.") && line.length <= 39, line)
        assertEquals(39, newest("ก".repeat(100)).length)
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
