package com.davhau.pebblelink

import io.rebble.libpebblecommon.database.entity.WatchPref
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ValuesTest {
    @Test
    fun everySettingSurvivesShowAndParse() {
        for (p in WatchPref.enumeratePrefs()) {
            val shown = SettingValues.show(p, p.defaultValue)
            assertEquals(p.defaultValue, SettingValues.parse(p, shown).value, p.id)
        }
    }

    @Test
    fun badValuesAreErrors() {
        for ((id, v) in listOf("clock24h" to "yes", "lightTimeoutMs" to "0", "lightIntensity" to "Dazzling", "lightColor" to "red", "qlUp" to "music")) {
            assertFailsWith<IllegalArgumentException>(id) { SettingValues.parse(WatchPref.from(id)!!, v) }
        }
    }

    private fun check(type: String = "normal", board: String = "obelix_pvt", recovery: String? = "v4.9.9", inRecovery: Boolean = false, battery: Int? = 80) =
        FlashRules.check(listOf(FlashRules.File(type, board, "v4.30.7")), "obelix_pvt", recovery, inRecovery, battery)

    @Test
    fun flashNeedsAWayBack() {
        check()
        check(recovery = null, inRecovery = true, battery = null)
        assertFailsWith<IllegalArgumentException> { check(recovery = null) }
        assertFailsWith<IllegalArgumentException> { check(type = "recovery") }
        assertFailsWith<IllegalArgumentException> { check(board = "obelix_pvt2") }
        assertFailsWith<IllegalArgumentException> { check(battery = 29) }
        assertFailsWith<IllegalArgumentException> { check(battery = null) }
        FlashRules.check(listOf(FlashRules.File("normal", "qemu_emery", "v1")), "qemu_emery", "v4.9.9", false, null)
        assertFailsWith<IllegalArgumentException> {
            FlashRules.check(listOf(FlashRules.File("normal", "qemu_emery", "v1")), "obelix_pvt", "v4.9.9", false, 80)
        }
    }

    @Test
    fun rawFramesAreChecked() {
        assertEquals(2001, RawProtocol.endpoint(RawProtocol.parse("000507d10000000001")))
        assertFailsWith<IllegalArgumentException> { RawProtocol.parse("0001beef01") }
        assertFailsWith<IllegalArgumentException> { RawProtocol.parse("000207d301") }
    }

    @Test
    fun aRepeatedCallRunsOnce() {
        val ledger = Ledger(keep = 2)
        assertTrue(ledger.enter("a").first)
        assertFalse(ledger.enter("a").first)
        assertNull(ledger.enter("a").result)
        ledger.enter("b")
        ledger.enter("c")
        assertTrue(ledger.enter("a").first)
    }

    @Test
    fun correctedWorkoutsStayPossible() {
        val a = WorkoutPause(200, 300)
        val b = WorkoutPause(300, 350)
        assertEquals(listOf(a, b), WorkoutRules.check(100, 400, 500, listOf(b, a)))
        assertEquals(emptyList(), WorkoutRules.check(100, 400, 500, emptyList()))
        for (bad in listOf(listOf(WorkoutPause(50, 150)), listOf(WorkoutPause(350, 401)), listOf(WorkoutPause(200, 200)), listOf(a, WorkoutPause(299, 310)))) {
            assertFailsWith<IllegalArgumentException> { WorkoutRules.check(100, 400, 500, bad) }
        }
        assertFailsWith<IllegalArgumentException> { WorkoutRules.check(100, 100, 500, emptyList()) }
        assertFailsWith<IllegalArgumentException> { WorkoutRules.check(100, 501, 500, emptyList()) }
        assertFailsWith<IllegalArgumentException> { WorkoutRules.check(100, 100_000, 200_000, emptyList()) }
    }
}
