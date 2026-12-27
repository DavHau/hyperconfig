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

    /** The first firmware's record layout. */
    private fun oldRecord(seq: Int, offset: Long, iv: List<Hrv.Interval>, flags: Int = 0, end: Int = 0, window: Long = START, sleep: Int = 0): ByteArray {
        val b = java.nio.ByteBuffer.allocate(64).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        b.put(1).put(flags.toByte()).putShort(seq.toShort()).putInt(window.toInt()).putInt(offset.toInt()).putInt(77).putShort(12)
            .put((sleep or (end shl 4)).toByte()).put(iv.size.toByte())
        for (x in iv) b.putShort(x.rrMs.toShort()).put(x.confidence.toByte()).put(((x.arrivalMs - offset) / 100).toByte())
        return b.array()
    }

    /** 11 intervals to a record, arriving in bursts, or at the given times. */
    private fun oldLog(rr: List<Int>, arrival: List<Long>? = null): List<Hrv.Record> {
        var t = 0L
        val at = arrival ?: rr.map { t += it; (t / 3200 + 1) * 3200 }
        return rr.indices.chunked(11).mapIndexed { seq, l ->
            Hrv.parse(oldRecord(seq, at[l[0]], l.map { Hrv.Interval(rr[it], 90, at[it]) }, if (seq == 0) 1 else 0))!!
        }
    }

    /** What the watch notes of a beat; [gap] as in the firmware's HRMBeatGap. */
    private class At(val ms: Long, val gap: Int = 0, val quality: Int = 97, val disturbed: Boolean = false)

    /** The firmware's record layout, with beat times on the sensor's clock. */
    private fun record(seq: Int, offset: Long, beats: List<At>, flags: Int = 0, end: Int = 0, window: Long = START, sleep: Int = 0): ByteArray {
        fun units(ms: Long) = (ms * 64 + 5) / 10
        val b = java.nio.ByteBuffer.allocate(64).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        b.put(2).put(flags.toByte()).putShort(seq.toShort()).putInt(window.toInt()).putInt(offset.toInt())
            .putInt(units(beats.firstOrNull()?.ms ?: 0).toInt()).putShort(12)
            .put((sleep or (end shl 4)).toByte()).put(beats.size.toByte())
        beats.forEachIndexed { i, x ->
            b.putShort((if (i == 0) 0 else units(x.ms) - units(beats[i - 1].ms)).toShort()).put(x.quality.toByte())
                .put((x.gap or if (x.disturbed) 4 else 0).toByte())
        }
        return b.array()
    }

    /** Like the watch: 11 beats to a record, which starts anew where the time does not fit; reported in bursts. */
    private fun logBeats(beats: List<At>, window: Long = START, drop: Set<Int> = emptySet(), flags: Int = 0): List<Hrv.Record> {
        val records = mutableListOf(mutableListOf<At>())
        var clock = 0L
        val up = mutableMapOf<At, Long>()
        for (x in beats) {
            val last = records.last().lastOrNull()
            if (last != null && x.gap == 1) clock += last.ms + 2000
            up[x] = clock + x.ms
            if (records.last().size == 11 || last != null && (x.gap == 1 || x.ms - last.ms > 10_000)) records += mutableListOf<At>()
            records.last() += x
        }
        return records.mapIndexed { seq, l -> record(seq, (up.getValue(l[0]) / 800 + 1) * 800, l, if (seq == 0) flags or 1 else flags, window = window) }
            .filterIndexed { i, _ -> i !in drop }.map { Hrv.parse(it)!! }
    }

    /** One beat more than intervals; an interval of 0 is a second in which samples were lost. */
    private fun times(rr: List<Int>): List<At> {
        var t = 500L
        return listOf(At(t, gap = 1)) + rr.map { t += if (it == 0) 1000 else it; At(t, gap = if (it == 0) 2 else 0) }
    }

    private fun log(rr: List<Int>, window: Long = START, drop: Set<Int> = emptySet(), flags: Int = 0) = logBeats(times(rr), window, drop, flags)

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
        val r = Hrv.parse(record(300, 70_000, listOf(At(71_000, gap = 1), At(71_812, quality = 55), At(75_000, gap = 3, disturbed = true)), flags = 6, end = 5, sleep = 2))!!
        assertEquals(listOf<Any>(2, 300, START, 70_000L, 454_400L, 12, 2, 5, true, true), listOf(r.version, r.seq, r.windowUtc, r.offsetMs, r.clock, r.motionMg, r.sleep, r.end, r.requested, r.last))
        assertEquals(listOf<List<Any>>(listOf(71_000L, 97, 1, false), listOf(71_812L, 55, 0, false), listOf(75_000L, 97, 3, true)), r.beats.map { listOf(it.ms, it.quality, it.gap, it.disturbed) })
        assertNull(Hrv.parse(ByteArray(64)))
        assertNull(Hrv.parse(ByteArray(63) { 1 }))
        assertNull(Hrv.parse(ByteArray(64).also { it[0] = 3 }))
        assertNull(Hrv.parse(record(0, 0, emptyList()).also { it[19] = 12 }))
    }

    @Test
    fun oldRecordsAreParsed() {
        val r = Hrv.parse(oldRecord(300, 70_000, listOf(Hrv.Interval(812, 55, 70_000), Hrv.Interval(0, 1, 73_200)), flags = 6, end = 5, sleep = 2))!!
        assertEquals(listOf<Any>(1, 300, 70_000L, 77L, 5, 1), listOf(r.version, r.seq, r.offsetMs, r.clock, r.end, r.count))
        assertEquals(listOf(812 to 70_000L, 0 to 73_200L), r.intervals.map { it.rrMs to it.arrivalMs })
    }

    @Test
    fun rawSamplesAddUp() {
        val b = java.nio.ByteBuffer.allocate(256).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        b.put(1).put(0).putShort(7).putInt(START.toInt()).putInt(123_456).put(2).put(3).putShort(9)
            .putInt(0x01020304).putInt(-1).putInt(4_000_000).putInt(-5)
        for (step in listOf(10, -1, -32768, 2, 32767, 3)) b.putShort(step.toShort())
        val r = Hrv.parseRaw(b.array())!!
        assertEquals(listOf<Any>(7, START, 123_456L, 9), listOf(r.seq, r.windowUtc, r.number, r.motionMg))
        assertEquals(listOf(0x01020304L, 0xffffffffL), r.settings)
        assertContentEquals(intArrayOf(4_000_000, 4_000_010, 3_967_242, 4_000_009), r.samples[0])
        assertContentEquals(intArrayOf(-5, -6, -4, -1), r.samples[1])
        assertNull(Hrv.parseRaw(b.array().also { it[13] = 57 }))
        assertNull(Hrv.parseRaw(b.array().also { it[12] = 3 }))
        assertNull(Hrv.parseRaw(ByteArray(255)))
    }

    /** What Goodix' library did: a result a second, each about as long as the last beats were. */
    @Test
    fun oneResultASecondIsNoMeasurement() {
        for ((seed, bpm) in listOf(40, 45, 50, 58).withIndex()) {
            val r = Random(seed)
            val rr = List(700) { 60_000 / bpm + r.nextInt(-60, 60) }
            val windows = Hrv.windows(oldLog(rr, List(700) { 1000L * (it + 1) }), p)
            assertTrue(windows.size >= 2)
            for (w in windows) {
                assertFalse(w.valid)
                if (w.beats > 250 && bpm < 58) assertTrue("not one per beat" in w.reason!!, "$bpm bpm: ${w.reason}")
            }
            // What passed before: enough seconds covered, a value like any other
            assertTrue(windows[0].coveredSeconds > 300 && windows[0].rmssd != null)
            assertEquals("0 of 20 windows", Hrv.night(DAY, windows, p).reason)
        }
        // The old records never count, not even where they fit the clock
        assertEquals("old firmware: its intervals are not beats", Hrv.windows(oldLog(heart(330)), p)[0].reason)
    }

    @Test
    fun moreResultsThanTheirLengthAllowsIsNoMeasurement() {
        // Adds up to the time, but every third beat has two more behind it
        val w = Hrv.windows(log(List(500) { listOf(1200, 1200, 1200, 200, 200)[it % 5] }), p)[0]
        assertEquals("74 results a minute at 50 bpm: not one per beat", w.reason)
        // Missed beats are no such fault
        val gone = heart(500).chunked(20).flatMap { listOf(it[0] + it[1]) + it.drop(2) }
        assertNull(Hrv.windows(log(gone), p)[0].reason)
    }

    @Test
    fun intervalsAddUpToTheTime() {
        val rr = heart(2000)
        val b = Hrv.beats(log(rr), p)
        assertEquals(rr, b.map { it.rrMs })
        assertEquals(rr.drop(1).sumOf { it.toLong() }, b.last().timeMs - b.first().timeMs)
        for (w in Hrv.windows(log(rr), p)) assertTrue(w.coveredSeconds < 302, "${w.coveredSeconds}")
    }

    @Test
    fun poorBeatsCostBothTheirIntervals() {
        val beats = times(heart(100)).mapIndexed { i, x -> At(x.ms, x.gap, quality = if (i == 40) 89 else 90, disturbed = i == 60) }
        assertEquals(listOf(39, 40, 59, 60), Hrv.beats(logBeats(beats), p).withIndex().filter { !it.value.accepted }.map { it.index })
        // A signal without a pulse in it
        val poor = Hrv.windows(logBeats(times(heart(400)).map { At(it.ms, it.gap, quality = 60) }), p)
        assertEquals("good intervals cover 0 of 300 s", poor[0].reason)
    }

    @Test
    fun aRestartedSensorStartsItsClockAnew() {
        val records = logBeats(times(heart(200)) + times(heart(200, seed = 2)))
        val b = Hrv.beats(records, p)
        assertEquals(400, b.size)
        assertEquals(1, b.drop(1).count { !it.joined })
        // The window's time goes on
        assertTrue(b.zipWithNext().all { (x, y) -> y.timeMs > x.timeMs })
        assertEquals(400 * 950 / 1000.0, b.last().timeMs / 1000.0, 8.0)
        // The first record after it got lost: only the smaller time tells
        val at = records.indexOfFirst { it.beats[0].gap == 1 && it.seq > 0 }
        val lost = Hrv.beats(records.filterIndexed { i, _ -> i != at }, p)
        assertEquals(1, lost.drop(1).count { !it.joined })
        assertTrue(lost.all { it.rrMs in 800..1100 })
        // The second clock is ahead of the first by the time its first records are there
        val longer = logBeats(times(heart(40)) + times(heart(200, seed = 2)))
        val from = longer.indexOfFirst { it.beats[0].gap == 1 && it.seq > 0 }
        val hole = Hrv.beats(longer.filterIndexed { i, _ -> i !in from..from + 5 }, p)
        assertEquals(1, hole.drop(1).count { !it.joined })
        assertEquals(240 * 950 / 1000.0, hole.last().timeMs / 1000.0, 8.0)
    }

    @Test
    fun beatsBeforeALossAreNotTrusted() {
        val at = times(heart(100).toMutableList().also { it[60] = 0 }).toMutableList()
        // No pulse to be found for a while after it
        at.subList(61, 75).clear()
        at[61] = At(at[61].ms, gap = 2)
        val b = Hrv.beats(logBeats(at), p)
        val offset = b[0].timeMs - at[1].ms
        for (x in b) assertEquals(x.timeMs - offset !in at[60].ms - 21_000 until at[61].ms, x.accepted, "${x.timeMs}")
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
        assertEquals(2, Hrv.segments(oldLog(rr.take(100) + 0 + rr.drop(100)), p).size)
        // A lost record
        assertEquals(2, Hrv.segments(log(heart(200), drop = setOf(9)), p).size)
        // No marker, but the beats come 30 s later than they add up to
        val late = oldLog(heart(110)).map {
            Hrv.Record(1, 0, it.seq + 10, it.windowUtc, it.offsetMs + 134_000, 0, 0, 0, 0, it.intervals.map { x -> Hrv.Interval(x.rrMs, 90, x.arrivalMs + 134_000) }, emptyList())
        }
        val silent = oldLog(heart(110)) + late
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
        Hrv.Window(START + 900L * i, 300, requested, 300, 0, 0, 290.0, 950.0, rmssd, irregular, if (valid) null else "bad", 90, 80, 5, 0)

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
