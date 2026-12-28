package com.davhau.pebblelink

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class SleepLogTest {
    /** The minute of the firmware's test_activity_algorithm_kraepelin__sleep_log. */
    private val minute = "b78d" + "0c" + "21436587a9fb0000" + "ff" + "bc02" + "1f"

    private fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test
    fun readsAMinute() {
        val m = SleepLog.parse(bytes(minute))!!
        for (on in listOf("valid", "inactive", "used", "charger", "offWrist", "definitelyNotWorn", "notWorn", "tracked", "scored")) {
            assertEquals(true, m[on], on)
        }
        for (off in listOf("started", "armMoves", "reset", "asleep")) assertEquals(false, m[off], off)
        assertEquals("restless", m["end"])
        assertEquals<Any?>((1..11).toList() + 15, m["angleChanges"])
        assertEquals(listOf<Any?>(12, 255, 700, 31), listOf("epochs", "awakeMinutes", "candidateMinutes", "offWristMinutes").map { m[it] })
    }

    @Test
    fun keepsWithinTheRecord() {
        assertNull(SleepLog.parse(ByteArray(14)))
        val m = SleepLog.parse(ByteArray(15) { -1 })!!
        assertEquals("unknown", m["end"])
        assertEquals<Any?>(List(16) { 15 }, m["angleChanges"])
        assertEquals(255, m["epochs"])
    }
}
