package com.davhau.pebblelink

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Heart rate variability from the watch's beat intervals. Pure functions: records in, numbers out.
 * The raw records stay in [HrvStore], so everything here can be computed again with other [Params].
 */
object Hrv {
    /** Data logging tag of the firmware's activity_hrv.c. */
    const val TAG = 0x485256u
    const val RECORD_SIZE = 64
    private const val HEADER_SIZE = 20

    /** Raw PPG samples of a capture. */
    const val RAW_TAG = 0x485257u
    const val RAW_RECORD_SIZE = 256
    private const val RAW_HEADER_SIZE = 32

    /** Beat times count 1/64 of a 100 Hz sample. */
    private const val TIME_HZ = 6400

    const val FLAG_DISCONTINUITY = 1
    const val FLAG_REQUESTED = 2
    const val FLAG_LAST = 4

    val ENDS = listOf(
        "running", "complete", "off wrist", "battery or charger", "no signal", "stopped", "out of range",
        "tracking stopped", "too much unsent data", "heart rate monitoring off", "awake",
    )

    data class Params(
        val minRrMs: Int = 375,
        val maxRrMs: Int = 2000,
        /** Lipponen & Tarvainen 2019, doi 10.1080/03091902.2019.1640306. */
        val alpha: Double = 5.2,
        val c1: Double = 0.13,
        val c2: Double = 0.17,
        val quartileBeats: Int = 91,
        val medianBeats: Int = 11,
        /** A beat has to look this much like the wearer's average pulse, in percent. Set against ECG, see the README. */
        val minQuality: Int = 90,
        /** Intervals may add up to this much more than the time they took, and the beats' number times their median. */
        val maxSumRatio: Double = 1.05,
        val maxCountRatio: Double = 1.15,
        /** Fewer beats without a gap give no thresholds to judge them by. */
        val minSegmentBeats: Int = 20,
        /**
         * Beats arrive this much later than their intervals add up to: some are missing without a marker.
         * Has to exceed the jitter of the algorithm's bursts, so shorter gaps pass. Set it from a raw export.
         */
        val silentGapMs: Int = 4000,
        /** The sensor's settling time at the start of a watch window. */
        val warmUpSeconds: Int = 20,
        val windowSeconds: Int = 300,
        val minCoveredSeconds: Int = 240,
        val minNightWindows: Int = 20,
        /** Both together look like an irregular rhythm: RMSSD / mean interval, and turning points as in noise. */
        val irregularRmssdRatio: Double = 0.1,
        val irregularMinTurning: Double = 0.54,
        val irregularMaxTurning: Double = 0.77,
        /** Share of irregular windows from which a night has no value. */
        val irregularNightShare: Double = 0.25,
        val trendDays: Int = 7,
        val trendMinNights: Int = 4,
        val rangeDays: Int = 60,
        val rangeMinNights: Int = 14,
        val rangeSd: Double = 1.0,
    )

    /**
     * [timeMs]: when the beat at its end was, on the sensor's clock; null in the first record version, which
     * only knows the arrival. rrMs 0 marks a gap there, and confidence is its cause then.
     */
    class Interval(val rrMs: Int, val confidence: Int, val arrivalMs: Long, val timeMs: Long? = null, val disturbed: Boolean = false)

    /** A beat as the watch found it. [time] counts [TIME_HZ] since the sensor started; [gap] is why no interval ends here, or 0. */
    class RawBeat(val time: Long, val quality: Int, val gap: Int, val disturbed: Boolean) {
        val ms get() = (time * 1000 + TIME_HZ / 2) / TIME_HZ
    }

    class Record(
        val version: Int, val flags: Int, val seq: Int, val windowUtc: Long, val offsetMs: Long, /** Sensor clock at the start. */ val clock: Long,
        val motionMg: Int, val sleep: Int, val end: Int, /** Version 1. */ val intervals: List<Interval>, /** Version 2. */ val beats: List<RawBeat>,
    ) {
        val requested get() = flags and FLAG_REQUESTED != 0
        val last get() = flags and FLAG_LAST != 0
        val count get() = beats.size + intervals.count { it.rrMs > 0 }
    }

    /** Null for a layout this version does not know. */
    fun parse(bytes: ByteArray): Record? {
        if (bytes.size != RECORD_SIZE || bytes[0].toInt() !in 1..2) return null
        val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        val u8 = { at: Int -> b.get(at).toInt() and 0xff }
        val u16 = { at: Int -> b.getShort(at).toInt() and 0xffff }
        val u32 = { at: Int -> b.getInt(at).toLong() and 0xffffffffL }
        val count = u8(19)
        if (HEADER_SIZE + 4 * count > RECORD_SIZE) return null
        val version = u8(0)
        val offset = u32(8)
        val clock = u32(12)
        val entries = List(count) { HEADER_SIZE + 4 * it }
        var time = clock
        return Record(
            version, flags = u8(1), seq = u16(2), windowUtc = u32(4), offsetMs = offset, clock = clock,
            motionMg = u16(16), sleep = u8(18) and 0xf, end = u8(18) shr 4,
            intervals = if (version != 1) emptyList() else entries.map { Interval(u16(it), u8(it + 2), offset + 100L * u8(it + 3)) },
            beats = if (version != 2) emptyList() else entries.map {
                time += u16(it)
                RawBeat(time, u8(it + 2), u8(it + 3) and 3, u8(it + 3) and 4 != 0)
            },
        )
    }

    /** Consecutive samples of a capture: [samples] by channel, as the sensor gave them, darkness being 0. */
    class RawRecord(val seq: Int, val windowUtc: Long, val number: Long, val motionMg: Int, val settings: List<Long>, val samples: List<IntArray>)

    fun parseRaw(bytes: ByteArray): RawRecord? {
        if (bytes.size != RAW_RECORD_SIZE || bytes[0].toInt() != 1) return null
        val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        val channels = b.get(12).toInt() and 0xff
        val steps = b.get(13).toInt() and 0xff
        if (channels !in 1..2 || RAW_HEADER_SIZE + 2 * channels * steps > RAW_RECORD_SIZE) return null
        return RawRecord(
            seq = b.getShort(2).toInt() and 0xffff, windowUtc = b.getInt(4).toLong() and 0xffffffffL, number = b.getInt(8).toLong() and 0xffffffffL,
            motionMg = b.getShort(14).toInt() and 0xffff,
            settings = List(channels) { b.getInt(16 + 4 * it).toLong() and 0xffffffffL },
            samples = List(channels) { c ->
                var value = b.getInt(24 + 4 * c)
                IntArray(steps + 1) { if (it > 0) value += b.getShort(RAW_HEADER_SIZE + 2 * ((it - 1) * channels + c)); value }
            },
        )
    }

    /** One beat interval, placed in time: milliseconds since the start of its watch window. */
    class Beat(val rrMs: Int, val timeMs: Long, /** Arrived so long after [timeMs]. */ val lateMs: Int, val confidence: Int, val accepted: Boolean, /** Joins the beat before it. */ val joined: Boolean)

    /** Every interval of one watch window, artifacts marked. */
    fun beats(records: List<Record>, p: Params): List<Beat> = segments(records, p).flatMap { s ->
        val rejected = rejected(s.map { it.rrMs }, p)
        val times = if (s[0].timeMs != null) LongArray(s.size) { s[it].timeMs!! } else times(s)
        s.mapIndexed { i, x ->
            // The first version's confidence is the library's own, of unknown meaning
            val good = x.timeMs == null || x.confidence >= p.minQuality && !x.disturbed
            Beat(x.rrMs, times[i], (x.arrivalMs - times[i]).toInt(), x.confidence, !rejected[i] && good, i > 0)
        }
    }

    /** Runs of intervals with nothing missing in between. */
    fun segments(records: List<Record>, p: Params): List<List<Interval>> {
        val sorted = records.sortedBy { it.seq }
        return if (sorted.any { it.version == 1 }) arrived(sorted, p) else timed(sorted)
    }

    /** The beats carry their time, so an interval is a difference and intervals add up to the time that passed. */
    private fun timed(records: List<Record>): List<List<Interval>> {
        // Runs of one sensor clock: records arrive late by a varying amount, the most punctual one ties it to the window
        val clocks = mutableListOf<MutableList<Record>>()
        for (r in records) {
            if (r.beats.isEmpty()) continue
            val last = clocks.lastOrNull()?.last()
            // The record that told of a restart can be missing; then the time since the window's start jumps
            val jumps = last != null && r.seq != last.seq + 1 && abs((r.offsetMs - r.beats[0].ms) - (last.offsetMs - last.beats[0].ms)) > CLOCK_JITTER_MS
            if (last == null || jumps || r.beats[0].gap == GAP_RESTART || r.clock < last.clock) clocks += mutableListOf<Record>()
            clocks.last() += r
        }
        val out = mutableListOf<MutableList<Interval>>()
        var seq = -1
        for (clock in clocks) {
            val start = clock.minOf { it.offsetMs - it.beats[0].ms }
            var before: RawBeat? = null
            val all = clock.flatMap { it.beats }
            // Noticed after the beat before the marked one, but the next beat can take its time
            val losses = all.indices.filter { all[it].gap == GAP_LOST }.map { all[max(0, it - 1)].ms - LOST_LATE_MS until all[it].ms }
            for (r in clock) {
                if (r.seq != seq + 1 || r.flags and FLAG_DISCONTINUITY != 0) before = null
                seq = r.seq
                for (x in r.beats) {
                    val a = before.takeIf { x.gap == 0 }
                    before = x
                    if (a == null) { out += mutableListOf<Interval>(); continue }
                    out.last() += Interval((x.ms - a.ms).toInt(), min(a.quality, x.quality), r.offsetMs + x.ms - r.beats[0].ms, start + x.ms, a.disturbed || x.disturbed || losses.any { x.ms in it })
                }
            }
        }
        return out.filter { it.isNotEmpty() }
    }

    private const val GAP_RESTART = 1
    private const val GAP_LOST = 2

    /** The watch notices lost samples up to 20 s later. (If the record that says so is lost as well, only the artifact rules are left.) */
    private const val LOST_LATE_MS = 21_000

    /** Records arrive late by a varying amount, but less than this. */
    private const val CLOCK_JITTER_MS = 5000

    private fun arrived(records: List<Record>, p: Params): List<List<Interval>> {
        val out = mutableListOf<MutableList<Interval>>(mutableListOf())
        fun split() { if (out.last().isNotEmpty()) out += mutableListOf<Interval>() }
        var seq = -1
        var sum = 0L
        // How late the last beats came, compared with the sum of the intervals
        val lags = ArrayDeque<Long>()
        for (r in records) {
            if (r.seq != seq + 1 || r.flags and FLAG_DISCONTINUITY != 0) split()
            seq = r.seq
            for (x in r.intervals) {
                if (x.rrMs == 0) { split(); continue }
                if (out.last().isEmpty()) { sum = 0; lags.clear() }
                sum += x.rrMs
                val lag = x.arrivalMs - sum
                if (lags.isNotEmpty() && lag - lags.min() > p.silentGapMs) {
                    split()
                    sum = x.rrMs.toLong()
                    lags.clear()
                }
                lags.addLast(x.arrivalMs - sum)
                if (lags.size > 20) lags.removeFirst()
                out.last() += x
            }
        }
        return out.filter { it.isNotEmpty() }
    }

    /**
     * The algorithm reports in bursts, so arrival times are late by a varying amount. The sum of the
     * intervals is exact but drifts from the watch's clock: anchor it to the most punctual recent beat.
     */
    private fun times(s: List<Interval>): LongArray {
        var sum = 0L
        val sums = LongArray(s.size) { sum += s[it].rrMs; sum }
        return LongArray(s.size) { i ->
            sums[i] + (max(0, i - 10)..min(s.size - 1, i + 10)).minOf { s[it].arrivalMs - sums[it] }
        }
    }

    /**
     * Whatever finds the beats: between two beats passes exactly their interval. A source that reports by the
     * clock instead has too many values for the time, which no artifact rule notices. Null if it fits.
     */
    fun misfit(b: List<Beat>, p: Params): String? {
        if (b.size < p.minSegmentBeats) return null
        // Two seconds for the jitter of arrival times
        val elapsed = (b.last().timeMs - b.first().timeMs + b.first().rrMs) / 1000.0 + 2
        val sum = b.sumOf { min(it.rrMs, p.maxRrMs) } / 1000.0
        if (sum > p.maxSumRatio * elapsed) return "intervals of ${sum.toInt()} s in ${elapsed.toInt()} s: not one per beat"
        val median = b.map { it.rrMs }.sorted()[b.size / 2] / 1000.0
        if (b.size * median > p.maxCountRatio * elapsed) {
            return "${(b.size * 60 / elapsed).toInt()} results a minute at ${(60 / median).toInt()} bpm: not one per beat"
        }
        return null
    }

    enum class Kind { ECTOPIC, MISSED, EXTRA, LONG_SHORT }

    /** True for intervals no difference may be taken from. */
    fun rejected(rr: List<Int>, p: Params): BooleanArray {
        if (rr.size < p.minSegmentBeats) return BooleanArray(rr.size) { true }
        val out = BooleanArray(rr.size) { rr[it] < p.minRrMs || rr[it] > p.maxRrMs }
        for ((i, kind) in artifacts(rr.map { it / 1000.0 }.toDoubleArray(), p)) {
            out[i] = true
            // The beat between two intervals is wrong, so both are. A missed beat spoils one.
            if (kind != Kind.MISSED && i + 1 < rr.size) out[i + 1] = true
        }
        return out
    }

    /**
     * Artifact detection of Lipponen & Tarvainen 2019, step by step like NeuroKit2's
     * signal_fixpeaks (MIT), which the tests compare against. Index into [rrs], intervals in seconds.
     */
    fun artifacts(rrs: DoubleArray, p: Params): List<Pair<Int, Kind>> {
        if (rrs.size < 4) return emptyList()
        // Beats, not intervals: the first one has no interval and gets the mean
        val rr = DoubleArray(rrs.size + 1) { if (it == 0) rrs.average() else rrs[it - 1] }
        val n = rr.size
        val d = DoubleArray(n) { if (it == 0) 0.0 else rr[it] - rr[it - 1] }
        d[0] = d.drop(1).average()
        val th1 = threshold(d, p)
        for (i in 0 until n) d[i] = if (th1[i] == 0.0) Double.NaN else d[i] / th1[i]
        // Reflected at the ends
        val at = { i: Int -> d[if (i < 0) -i else if (i >= n) 2 * (n - 1) - i else i] }
        val s12 = DoubleArray(n) { if (d[it] > 0) nanMax(at(it - 1), at(it + 1)) else if (d[it] < 0) nanMin(at(it - 1), at(it + 1)) else 0.0 }
        val s22 = DoubleArray(n) { if (d[it] >= 0) nanMin(at(it + 1), at(it + 2)) else if (d[it] < 0) nanMax(at(it + 1), at(it + 2)) else 0.0 }
        val med = rolling(rr, p.medianBeats) { quantile(it, 0.5) }
        val m = DoubleArray(n) { (rr[it] - med[it]).let { x -> if (x < 0) 2 * x else x } }
        val th2 = threshold(m, p)
        for (i in 0 until n) m[i] = if (th2[i] == 0.0) Double.NaN else m[i] / th2[i]

        val found = mutableListOf<Pair<Int, Kind>>()
        var i = 0
        while (i < n - 2) {
            // Written as the negation: NaN goes on, as in the original
            if (abs(d[i]) <= 1) { i++; continue }
            if (d[i] > 1 && s12[i] < -p.c1 * d[i] - p.c2 || d[i] < -1 && s12[i] > -p.c1 * d[i] + p.c2) {
                found += i to Kind.ECTOPIC
                i++
                continue
            }
            if (!(abs(d[i]) > 1 || abs(m[i]) > 3)) { i++; continue }
            val candidates = if (abs(d[i + 1]) < abs(d[i + 2])) listOf(i, i + 1) else listOf(i)
            for (j in candidates) {
                val long = d[j] > 1 && s22[j] < -1
                val short = d[j] < -1 && s22[j] > 1
                if (long || short || abs(m[j]) > 3) {
                    found += j to when {
                        short && abs(rr[j] + rr[j + 1] - med[j]) < th2[j] -> Kind.EXTRA
                        long && abs(rr[j] / 2 - med[j]) < th2[j] -> Kind.MISSED
                        else -> Kind.LONG_SHORT
                    }
                }
                i++
            }
        }
        // The original never looks at the last two beats
        for (j in n - 2 until n) if (abs(m[j]) > 3) found += j to Kind.LONG_SHORT
        return found.filter { it.first > 0 }.map { it.first - 1 to it.second }.distinct()
    }

    private fun nanMax(a: Double, b: Double) = if (a.isNaN() || b.isNaN()) Double.NaN else max(a, b)
    private fun nanMin(a: Double, b: Double) = if (a.isNaN() || b.isNaN()) Double.NaN else min(a, b)

    private fun threshold(x: DoubleArray, p: Params) = rolling(DoubleArray(x.size) { abs(x[it]) }, p.quartileBeats) {
        p.alpha * (quantile(it, 0.75) - quantile(it, 0.25)) / 2
    }

    /** Centred window, shorter at the ends; [f] gets it sorted. */
    private fun rolling(x: DoubleArray, width: Int, f: (DoubleArray) -> Double) = DoubleArray(x.size) {
        f(x.copyOfRange(max(0, it - width / 2), min(x.size, it + width / 2 + 1)).apply { sort() })
    }

    private fun quantile(sorted: DoubleArray, q: Double): Double {
        val at = q * (sorted.size - 1)
        val low = at.toInt()
        return sorted[low] + (at - low) * (sorted[min(low + 1, sorted.size - 1)] - sorted[low])
    }

    /** Root mean square of differences between neighbours that are both accepted; null without any. */
    fun rmssd(beats: List<Beat>): Double? {
        var sum = 0.0
        var count = 0
        for (i in 1 until beats.size) {
            if (beats[i].joined && beats[i].accepted && beats[i - 1].accepted) {
                val d = (beats[i].rrMs - beats[i - 1].rrMs).toDouble()
                sum += d * d
                count++
            }
        }
        return if (count == 0) null else sqrt(sum / count)
    }

    /** Share of accepted beats that are a local extreme: 2/3 for noise, less with breathing in it. */
    private fun turning(beats: List<Beat>): Double {
        var turns = 0
        var count = 0
        for (i in 2 until beats.size) {
            if (!beats[i].joined || !beats[i - 1].joined || (i - 2..i).any { !beats[it].accepted }) continue
            count++
            val a = beats[i - 1].rrMs - beats[i - 2].rrMs
            val b = beats[i].rrMs - beats[i - 1].rrMs
            if (a > 0 && b < 0 || a < 0 && b > 0) turns++
        }
        return if (count == 0) 0.0 else turns.toDouble() / count
    }

    class Window(
        /** Epoch seconds. */
        val start: Long,
        val seconds: Int,
        val requested: Boolean,
        val beats: Int,
        val rejected: Int,
        val gaps: Int,
        val coveredSeconds: Double,
        val meanRrMs: Double?,
        val rmssd: Double?,
        val irregular: Boolean,
        /** Why the window does not count; null if it does. */
        val reason: String?,
        val medianConfidence: Int?,
        val minConfidence: Int?,
        val maxMotionMg: Int,
        /** Median delay of the beats' arrival, compared with the sum of their intervals: the usual burst. */
        val medianLateMs: Int,
    ) {
        val end get() = start + seconds
        val valid get() = reason == null
    }

    /** Cuts one watch window, which can be a whole night, into analysis windows. */
    fun windows(records: List<Record>, p: Params): List<Window> {
        val first = records.firstOrNull() ?: return emptyList()
        val beats = beats(records, p)
        val lengthMs = 1000L * p.windowSeconds
        val cut = beats.filter { it.timeMs >= 1000L * p.warmUpSeconds }
            .groupBy { ((it.timeMs - 1000L * p.warmUpSeconds) / lengthMs).toInt() }
            .toSortedMap()
        // The watch stops with the first report after the end: a few beats over are no window of their own
        if (cut.size > 1 && cut.getValue(cut.lastKey()).size < p.minSegmentBeats) cut.remove(cut.lastKey())
        return cut.map { (index, b) ->
                val startMs = 1000L * p.warmUpSeconds + index * lengthMs
                val accepted = b.filter { it.accepted }
                val covered = accepted.sumOf { it.rrMs } / 1000.0
                val mean = if (accepted.isEmpty()) null else accepted.map { it.rrMs }.average()
                val rmssd = rmssd(b)
                val irregular = rmssd != null && mean != null && rmssd / mean > p.irregularRmssdRatio &&
                    turning(b) in p.irregularMinTurning..p.irregularMaxTurning
                val confidence = b.map { it.confidence }.sorted()
                val reason = misfit(b, p) ?: when {
                    first.version == 1 -> "old firmware: its intervals are not beats"
                    covered < p.minCoveredSeconds -> "good intervals cover ${covered.toInt()} of ${p.windowSeconds} s"
                    rmssd == null -> "no neighbouring good intervals"
                    else -> null
                }
                Window(
                    start = first.windowUtc + startMs / 1000,
                    seconds = p.windowSeconds,
                    requested = first.requested,
                    beats = b.size,
                    rejected = b.size - accepted.size,
                    gaps = b.drop(1).count { !it.joined },
                    coveredSeconds = covered,
                    meanRrMs = mean,
                    rmssd = rmssd,
                    irregular = irregular,
                    reason = reason,
                    medianConfidence = confidence.getOrNull(confidence.size / 2),
                    minConfidence = confidence.firstOrNull(),
                    maxMotionMg = records.filter { it.offsetMs in startMs - 15_000 until startMs + lengthMs }.maxOfOrNull { it.motionMg } ?: 0,
                    medianLateMs = b.map { it.lateMs }.sorted()[b.size / 2],
                )
            }
    }

    class Night(val date: LocalDate, val windows: Int, val valid: Int, val irregular: Int, val rmssd: Double?, /** Why there is no value. */ val reason: String?, /** Epoch seconds of the last valid window's end. */ val end: Long)

    /** The night that ends on the returned day: noon to noon. */
    fun nightOf(epoch: Long, zone: ZoneId): LocalDate = Instant.ofEpochSecond(epoch).atZone(zone).toLocalDateTime().plusHours(12).toLocalDate()

    /** Health Connect takes 1 to 200 ms. */
    private val STORABLE = 1.0..200.0

    fun night(date: LocalDate, all: List<Window>, p: Params): Night {
        val scheduled = all.filter { !it.requested }
        val valid = scheduled.filter { it.valid }
        val irregular = valid.count { it.irregular }
        val used = valid.filter { !it.irregular }
        val mean = if (used.isEmpty()) null else used.map { it.rmssd!! }.average()
        val reason = when {
            valid.isNotEmpty() && irregular >= p.irregularNightShare * valid.size -> "irregular intervals"
            used.size < p.minNightWindows -> "${used.size} of ${p.minNightWindows} windows"
            mean!! !in STORABLE -> "out of range"
            else -> null
        }
        return Night(date, scheduled.size, valid.size, irregular, mean.takeIf { reason == null }, reason, valid.maxOfOrNull { it.end } ?: 0)
    }

    class Trend(val nights: Int, val mean: Double, val rangeNights: Int, val low: Double?, val high: Double?) {
        val position get() = if (low == null || high == null) "no range yet" else if (mean < low) "below" else if (mean > high) "above" else "within"
    }

    /** The last days' mean against the usual range, both of ln RMSSD; given back in milliseconds. */
    fun trend(nights: Map<LocalDate, Double>, today: LocalDate, p: Params): Trend? {
        fun last(days: Int) = nights.filterKeys { it > today.minusDays(days.toLong()) && it <= today }.values.map { ln(it) }
        val recent = last(p.trendDays)
        if (recent.size < p.trendMinNights) return null
        val usual = last(p.rangeDays)
        val mean = usual.average()
        val sd = sqrt(usual.sumOf { (it - mean) * (it - mean) } / max(1, usual.size - 1))
        val ranged = usual.size >= p.rangeMinNights
        return Trend(
            recent.size, exp(recent.average()), usual.size,
            if (ranged) exp(mean - p.rangeSd * sd) else null, if (ranged) exp(mean + p.rangeSd * sd) else null,
        )
    }
}
