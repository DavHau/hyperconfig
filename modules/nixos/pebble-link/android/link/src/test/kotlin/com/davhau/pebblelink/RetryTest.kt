package com.davhau.pebblelink

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class RetryTest {
    /** Attempts that fail after `each` ms, for `ms`: when each began, and for how long the CPU was kept awake. */
    private fun outage(retry: Retry, first: Pause, ms: Long, each: Long = 100): Pair<List<Long>, Long> {
        val starts = mutableListOf<Long>()
        var now = 0L
        var awake = 0L
        var pause = first
        while (now + pause.ms < ms) {
            now += pause.ms
            starts += now
            if (pause.awake) awake += pause.ms + each
            now += each
            pause = retry.failed(each, true)
        }
        return starts to awake
    }

    @Test
    fun everyFewSecondsAfterALossThenRarely() {
        val retry = Retry()
        val (starts, awake) = outage(retry, retry.lost(3_600_000), 4 * 3_600_000)
        assertEquals(1_000, starts[0])
        val early = starts.filter { it < 290_000 }
        assertTrue(early.zipWithNext().all { (a, b) -> b - a <= 3_100 }, "$early")
        assertTrue(awake <= 310_000, "$awake")
        val late = starts.count { it >= 3_600_000 }
        assertTrue(late <= 3 * 12, "$late attempts in the last 3 hours")
    }

    @Test
    fun slowAttemptsUseTheAllowanceToo() {
        val retry = Retry()
        val (_, awake) = outage(retry, retry.lost(3_600_000), 3_600_000, each = 20_000)
        assertTrue(awake <= 330_000, "$awake")
    }

    @Test
    fun aLongOutageLeavesNoDebt() {
        val retry = Retry()
        outage(retry, retry.lost(3_600_000), 12 * 3_600_000, each = 8_000)
        assertEquals(Pause(1_000, true), retry.lost(30 * 60_000))
        val (starts, _) = outage(retry, Pause(1_000, true), 160_000)
        assertTrue(starts.zipWithNext().all { (a, b) -> b - a <= 3_100 }, "$starts")
    }

    @Test
    fun anAttemptThePhoneSleptThroughCostsNoMoreThanAnother() {
        val retry = Retry()
        retry.failed(600_000, true)
        repeat(10) { assertTrue(retry.failed(100, true).awake) }
    }

    @Test
    fun aConnectionThatKeepsBreakingDoesNotKeepThePhoneAwake() {
        for (up in listOf(500L, 5_000L, 15_000L)) {
            val retry = Retry()
            var quick = 0
            var now = 0L
            while (now < 6 * 3_600_000) {
                val pause = retry.lost(up)
                if (pause.awake) quick++
                now += up + pause.ms
            }
            assertEquals(300, quick, "connections of $up ms")
        }
    }

    @Test
    fun timeWithoutNetworkCostsNothing() {
        val retry = Retry()
        retry.lost(3_600_000)
        repeat(100) { assertFalse(retry.failed(10, false).awake) }
        assertEquals(Pause(2_900, true), retry.failed(100, true))
    }

    @Test
    fun aReplacedPhoneBacksOff() {
        val retry = Retry()
        assertEquals(listOf(30_000L, 60_000L, 120_000L, 240_000L, 300_000L, 300_000L), List(6) { retry.replaced().ms })
    }
}
