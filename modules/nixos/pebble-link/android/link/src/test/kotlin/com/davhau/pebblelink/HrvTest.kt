package com.davhau.pebblelink

import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import kotlin.math.PI
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class HrvTest {
    private val p = Hrv.Params()

    /** The firmware's record layout. */
    private fun record(seq: Int, offset: Long, iv: List<Hrv.Interval>, flags: Int = 0, end: Int = 0, window: Long = START, sleep: Int = 0): ByteArray {
        val b = java.nio.ByteBuffer.allocate(64).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        b.put(1).put(flags.toByte()).putShort(seq.toShort()).putInt(window.toInt()).putInt(offset.toInt()).putInt(77).putShort(12)
            .put((sleep or (end shl 4)).toByte()).put(iv.size.toByte())
        for (x in iv) b.putShort(x.rrMs.toShort()).put(x.confidence.toByte()).put(((x.arrivalMs - offset) / 100).toByte())
        return b.array()
    }

    /** Like the watch: 11 intervals to a record, arriving in bursts of up to four. */
    private fun log(rr: List<Int>, window: Long = START, drop: Set<Int> = emptySet(), flags: Int = 0): List<Hrv.Record> {
        var t = 0L
        val at = rr.map { t += it; (t / 3200 + 1) * 3200 }
        return rr.indices.chunked(11).mapIndexed { seq, l ->
            record(seq, at[l[0]], l.map { Hrv.Interval(rr[it], 90, at[it]) }, if (seq == 0) flags or 1 else flags, window = window)
        }.filterIndexed { i, _ -> i !in drop }.map { Hrv.parse(it)!! }
    }

    /** Breathing plus a slow drift plus noise. */
    private fun heart(n: Int, seed: Int = 1, breathing: Double = 25.0, noise: Double = 8.0): List<Int> {
        val r = Random(seed)
        var t = 0.0
        return List(n) {
            val rr = 950 + breathing * sin(2 * PI * 0.25 * t) + 30 * sin(2 * PI * 0.01 * t) + noise * (r.nextDouble() * 2 - 1)
            t += rr / 1000
            rr.roundToInt()
        }
    }

    private fun plain(rr: List<Int>) = sqrt(rr.zipWithNext { a, b -> (b - a).toDouble() * (b - a) }.average())
    private fun value(rr: List<Int>) = Hrv.rmssd(Hrv.beats(log(rr), p))!!

    @Test
    fun recordsAreParsed() {
        val r = Hrv.parse(record(300, 70_000, listOf(Hrv.Interval(812, 55, 70_000), Hrv.Interval(0, 1, 73_200)), flags = 6, end = 5, sleep = 2))!!
        assertEquals(listOf<Any>(300, START, 70_000L, 77L, 12, 2, 5, true, true), listOf(r.seq, r.windowUtc, r.offsetMs, r.frame, r.motionMg, r.sleep, r.end, r.requested, r.last))
        assertEquals(listOf(812 to 70_000L, 0 to 73_200L), r.intervals.map { it.rrMs to it.arrivalMs })
        assertNull(Hrv.parse(ByteArray(64)))
        assertNull(Hrv.parse(ByteArray(63) { 1 }))
        assertNull(Hrv.parse(record(0, 0, emptyList()).also { it[19] = 12 }))
    }

    @Test
    fun alternatingIntervalsGiveTheirDifference() {
        // Every difference is 40 ms, by construction
        assertEquals(40.0, value(List(400) { if (it % 2 == 0) 900 else 940 }), 1e-9)
    }

    @Test
    fun cleanSeriesLosesLittle() {
        var rejected = 0
        for (seed in 1..20) {
            val rr = heart(320, seed)
            val b = Hrv.beats(log(rr), p)
            rejected += b.count { !it.accepted }
            assertEquals(plain(rr), Hrv.rmssd(b)!!, 0.5)
        }
        // The method calls some good beats artifacts, NeuroKit2's as well: 1 % is plenty
        assertTrue(rejected < 20 * 320 / 100, "$rejected rejected")
    }

    @Test
    fun artifactsAreRemoved() {
        for (seed in 1..20) {
            val clean = heart(320, seed)
            val truth = plain(clean)
            val missed = clean.toMutableList().apply { for (i in listOf(250, 160, 60)) { this[i] += removeAt(i + 1) } }
            val extra = clean.toMutableList().apply { for (i in listOf(250, 160, 60)) { val x = this[i]; this[i] = x * 2 / 5; add(i + 1, x - x * 2 / 5) } }
            val shifted = clean.toMutableList().apply { for (i in listOf(250, 160, 60)) { this[i] -= 250; this[i + 1] += 250 } }
            for ((name, rr) in mapOf("missed" to missed, "extra" to extra, "shifted" to shifted)) {
                assertTrue(plain(rr) > 2 * truth, "$name: the artifacts matter")
                assertEquals(truth, value(rr), 0.06 * truth, "$name, seed $seed")
            }
        }
    }

    @Test
    fun nothingIsJoinedAcrossAGap() {
        val rr = List(100) { 800 } + List(100) { 1000 }
        val marked = log(rr.take(100) + 0 + rr.drop(100))
        assertEquals(0.0, Hrv.rmssd(Hrv.beats(marked, p))!!)
        assertEquals(2, Hrv.segments(marked, p).size)
        // A lost record
        assertEquals(2, Hrv.segments(log(heart(200), drop = setOf(9)), p).size)
        // No marker, but the beats come 30 s later than they add up to
        val silent = log(heart(110)) + log(heart(110)).map {
            Hrv.Record(0, it.seq + 10, it.windowUtc, it.offsetMs + 134_000, 0, 0, 0, 0, it.intervals.map { x -> Hrv.Interval(x.rrMs, 90, x.arrivalMs + 134_000) })
        }
        assertEquals(2, Hrv.segments(silent, p).size)
        assertEquals(1, Hrv.segments(log(heart(3000)), p).size)
    }

    @Test
    fun windowsNeedCoverage() {
        val full = Hrv.windows(log(heart(700)), p)
        assertEquals(listOf(true, true, false), full.map { it.valid })
        assertEquals(START + 20, full[0].start)
        assertEquals(300.0, full[0].coveredSeconds, 3.0)
        assertEquals(63.2, 60_000 / full[0].meanRrMs!!, 0.5)
        // 70 s missing in the first window
        val holes = Hrv.windows(log(heart(700), drop = (5..11).toSet()).toList(), p)
        assertFalse(holes[0].valid)
        assertTrue(holes[1].valid)
        assertNotNull(holes[0].rmssd)
    }

    @Test
    fun aFewBeatsOverAreNoWindow() {
        // 320 s and four beats
        assertEquals(listOf(true), Hrv.windows(log(List(360) { if (it % 2 == 0) 880 else 920 }), p).map { it.valid })
        // Alone they are shown: something was measured
        assertEquals(listOf(false), Hrv.windows(log(List(27) { 900 }), p).map { it.valid })
    }

    @Test
    fun irregularRhythmIsSuppressed() {
        val r = Random(3)
        // Like atrial fibrillation: no order from beat to beat
        val fibrillation = List(400) { (500 + 600 * r.nextDouble()).roundToInt() }
        assertTrue(Hrv.windows(log(fibrillation), p)[0].irregular)
        // Strong breathing is no irregular rhythm, though its RMSSD is as large
        val young = heart(400, breathing = 170.0, noise = 10.0)
        assertTrue(plain(young) / young.average() > p.irregularRmssdRatio)
        assertFalse(Hrv.windows(log(young), p)[0].irregular)

        val windows = (0 until 25).map { window(it, if (it < 8) 150.0 else 40.0, irregular = it < 8) }
        assertEquals("irregular intervals", Hrv.night(DAY, windows, p).reason)
    }

    private fun window(i: Int, rmssd: Double, irregular: Boolean = false, valid: Boolean = true, requested: Boolean = false) =
        Hrv.Window(START + 900L * i, 300, requested, 300, 0, 0, 290.0, 950.0, rmssd, irregular, valid, 90, 80, 5, 0)

    @Test
    fun nightIsTheMeanOfItsValidWindows() {
        val good = (0 until 20).map { window(it, 30.0 + it) }
        val night = Hrv.night(DAY, good + window(20, 500.0, valid = false) + window(21, 500.0, requested = true) + window(22, 180.0, irregular = true), p)
        assertEquals(39.5, night.rmssd!!, 1e-9)
        assertEquals(listOf(22, 21, 1), listOf(night.windows, night.valid, night.irregular))
        assertEquals(good.last().end + 3 * 900, night.end)
        assertEquals("19 of 20 windows", Hrv.night(DAY, good.drop(1), p).reason)
        assertEquals("out of range", Hrv.night(DAY, good.indices.map { window(it, 0.2) }, p).reason)
        assertEquals("0 of 20 windows", Hrv.night(DAY, emptyList(), p).reason)
    }

    @Test
    fun nightBelongsToItsMorning() {
        val zone = ZoneId.of("Europe/Berlin")
        fun of(t: String) = Hrv.nightOf(LocalDateTime.parse(t).atZone(zone).toEpochSecond(), zone)
        assertEquals(LocalDate.of(2026, 3, 29), of("2026-03-28T23:00"))
        assertEquals(LocalDate.of(2026, 3, 29), of("2026-03-29T11:59"))
        assertEquals(LocalDate.of(2026, 3, 30), of("2026-03-29T12:00"))
        assertEquals(LocalDate.of(2026, 10, 25), of("2026-10-25T02:30"))
    }

    @Test
    fun trendComparesWithTheUsualRange() {
        val nights = (0L until 60).associate { DAY.minusDays(it) to if (it % 2 == 0L) 38.0 else 42.0 }
        val same = Hrv.trend(nights, DAY, p)!!
        assertEquals("within", same.position)
        assertEquals(listOf(7, 60), listOf(same.nights, same.rangeNights))
        val low = Hrv.trend(nights.mapValues { (d, v) -> if (d > DAY.minusDays(7)) 25.0 else v }, DAY, p)!!
        assertEquals("below", low.position)
        assertEquals(25.0, low.mean, 1e-9)
        assertEquals("no range yet", Hrv.trend(nights.filterKeys { it > DAY.minusDays(10) }, DAY, p)!!.position)
        assertNull(Hrv.trend(nights.filterKeys { it > DAY.minusDays(3) }, DAY, p))
        assertEquals(exp((ln(38.0) * 4 + ln(42.0) * 3) / 7), same.mean, 1e-9)
    }

    @Test
    fun awkwardInputDoesNotBreak() {
        assertTrue(Hrv.windows(emptyList(), p).isEmpty())
        assertNull(Hrv.rmssd(Hrv.beats(log(List(5) { 900 }), p)))
        assertTrue(Hrv.beats(log(heart(300).map { if (it % 7 == 0) 3000 else it }), p).none { it.accepted && it.rrMs == 3000 })
        assertContentEquals(BooleanArray(30), Hrv.rejected(List(30) { 900 }, p))
        val out = Hrv.windows(log(List(400) { listOf(60_000, 1, 900, 375, 2000)[it % 5] }), p)
        assertTrue(out.none { it.valid })
    }

    /** hrv-neurokit.txt: series and what NeuroKit2 0.3.0 finds in them, made by hrv_reference.py. */
    @Test
    fun sameArtifactsAsNeuroKit() {
        val cases = javaClass.getResource("/hrv-neurokit.txt")!!.readText().removeSuffix("\n").split("\n").chunked(2)
        assertEquals(40, cases.size)
        // An empty second line means none; most cases must have some
        assertTrue(cases.count { it[1].isNotEmpty() } > 25)
        for ((n, case) in cases.withIndex()) {
            val rr = case[0].split(' ').map { it.toInt() }
            val expected = case[1].split(' ').filter { it.isNotEmpty() }.map { it.toInt() }.toSet()
            // The last two are ours alone
            val found = Hrv.artifacts(DoubleArray(rr.size) { rr[it] / 1000.0 }, p).map { it.first }.filter { it < rr.size - 2 }.toSet()
            assertEquals(expected.filter { it < rr.size - 2 }.toSet(), found, "case $n")
        }
    }

    @Test
    fun watchSettingsHaveTheFirmwaresLayout() {
        val night = HrvSchedule("on", start = 1380, end = 420, window = 5, period = 15, minBattery = 20)
        assertEquals("016405a40105000f0014", night.hex())
        assertEquals(night, HrvSchedule.parse(night.hex()))
        assertNull(HrvSchedule.parse("016405"))
        assertEquals("80436d3805", HrvRequest.hex(946684800, 5))
        for (bad in listOf(night.copy(period = 4), night.copy(start = 1440), night.copy(mode = "On"), night.copy(minBattery = 101))) {
            assertFailsWith<IllegalArgumentException> { bad.hex() }
        }
    }

    private companion object {
        val DAY: LocalDate = LocalDate.of(2026, 3, 1)
        val START = DAY.atStartOfDay().toEpochSecond(ZoneOffset.UTC)
    }
}
