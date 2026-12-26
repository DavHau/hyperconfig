package com.davhau.pebblelink

import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.records.HeartRateVariabilityRmssdRecord
import androidx.health.connect.client.records.metadata.Device
import androidx.health.connect.client.records.metadata.Metadata
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

/** Beat intervals from the watch: stored, one value per night computed, and that one written to Health Connect. */
class HrvLog(private val ctx: Context, private val exportOn: () -> Boolean) {
    private val store = HrvStore(ctx)
    private val prefs = ctx.getSharedPreferences("pebble-link-hrv", Context.MODE_PRIVATE)
    private val running = Mutex()
    private val zone get() = ZoneId.systemDefault()

    @Volatile private var failure: String? = null

    /** For the data logging of libpebble3, before it confirms the records to the watch. */
    fun add(data: ByteArray): Boolean = store.add(data)

    // --- rules

    private class Rule(val get: (Hrv.Params) -> Number, val set: (Hrv.Params, Double) -> Hrv.Params)

    private val rules = mapOf(
        "minRrMs" to Rule({ it.minRrMs }) { p, v -> p.copy(minRrMs = v.toInt()) },
        "maxRrMs" to Rule({ it.maxRrMs }) { p, v -> p.copy(maxRrMs = v.toInt()) },
        "alpha" to Rule({ it.alpha }) { p, v -> p.copy(alpha = v) },
        "c1" to Rule({ it.c1 }) { p, v -> p.copy(c1 = v) },
        "c2" to Rule({ it.c2 }) { p, v -> p.copy(c2 = v) },
        "quartileBeats" to Rule({ it.quartileBeats }) { p, v -> p.copy(quartileBeats = v.toInt()) },
        "medianBeats" to Rule({ it.medianBeats }) { p, v -> p.copy(medianBeats = v.toInt()) },
        "minSegmentBeats" to Rule({ it.minSegmentBeats }) { p, v -> p.copy(minSegmentBeats = v.toInt()) },
        "silentGapMs" to Rule({ it.silentGapMs }) { p, v -> p.copy(silentGapMs = v.toInt()) },
        "warmUpSeconds" to Rule({ it.warmUpSeconds }) { p, v -> p.copy(warmUpSeconds = v.toInt()) },
        "windowSeconds" to Rule({ it.windowSeconds }) { p, v -> p.copy(windowSeconds = v.toInt()) },
        "minCoveredSeconds" to Rule({ it.minCoveredSeconds }) { p, v -> p.copy(minCoveredSeconds = v.toInt()) },
        "minNightWindows" to Rule({ it.minNightWindows }) { p, v -> p.copy(minNightWindows = v.toInt()) },
        "irregularRmssdRatio" to Rule({ it.irregularRmssdRatio }) { p, v -> p.copy(irregularRmssdRatio = v) },
        "irregularNightShare" to Rule({ it.irregularNightShare }) { p, v -> p.copy(irregularNightShare = v) },
        "trendDays" to Rule({ it.trendDays }) { p, v -> p.copy(trendDays = v.toInt()) },
        "rangeDays" to Rule({ it.rangeDays }) { p, v -> p.copy(rangeDays = v.toInt()) },
        "rangeSd" to Rule({ it.rangeSd }) { p, v -> p.copy(rangeSd = v) },
    )

    private fun params(): Hrv.Params = rules.entries.fold(Hrv.Params()) { p, (name, rule) ->
        prefs.getString(name, null)?.toDoubleOrNull()?.let { rule.set(p, it) } ?: p
    }

    /** Shows or changes the rules; `default` resets one. Changed rules apply to every stored night. */
    suspend fun rules(values: JSONObject?): JSONObject {
        if (values != null && values.length() > 0) {
            val edit = prefs.edit()
            for (name in values.keys()) {
                require(name in rules) { "no such rule: $name (one of ${rules.keys.joinToString()})" }
                val text = values.get(name).toString()
                if (text == "default") {
                    edit.remove(name)
                } else {
                    if (rules.getValue(name).get(Hrv.Params()) is Int) {
                        // Below 10 s there are more windows than beats
                        val least = if (name == "windowSeconds") 10 else 1
                        require((text.toIntOrNull() ?: 0) in least..100_000) { "$name takes a whole number from $least, or default" }
                    } else {
                        require((text.toDoubleOrNull() ?: 0.0).let { it > 0 && it < 1000 }) { "$name takes a number above 0, or default" }
                    }
                    edit.putString(name, text)
                }
            }
            edit.commit()
            store.changedAll()
            process()
        }
        val p = params()
        return JSONObject().apply { rules.forEach { (name, rule) -> put(name, rule.get(p)) } }
    }

    // --- nights

    /** Computes nights with new data, and brings Health Connect in line. Cheap when there is nothing to do. */
    suspend fun process() = running.withLock {
        val now = System.currentTimeMillis() / 1000
        // The nights with their revisions before the rules and the records
        val nights = store.nights(LocalDate.EPOCH).filter { it.dirty }
        val p = params()
        for (n in nights) {
            try {
                val result = Hrv.night(n.date, nightWindows(n.date, p), p)
                // Dirty until it is over, so that it reaches Health Connect once and not after every window
                store.update(result, n.revision.takeIf { over(n, result.end, now) })
            } catch (e: RuntimeException) {
                Log.e("pebble-link", "HRV night ${n.date} not computed", e)
            }
        }
        failure = try {
            export(now)
            null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w("pebble-link", "HRV not written to Health Connect", e)
            "$e"
        }
    }

    private fun nightWindows(date: LocalDate, p: Hrv.Params): List<Hrv.Window> {
        // Wide enough for any time zone and a watch window that starts a day before
        val noon = date.atTime(12, 0).toEpochSecond(ZoneOffset.UTC)
        return store.windows(noon - 3 * 86400, noon + 86400).flatMap { w ->
            val records = w.mapNotNull(Hrv::parse)
            val first = records[0]
            if (first.requested) return@flatMap emptyList()
            val zone = store.zone(first.windowUtc)
            // The computation is the slow part: only for windows that touch this night
            val lastNight = Hrv.nightOf(first.windowUtc + records.last().offsetMs / 1000 + p.windowSeconds, zone)
            if (date < Hrv.nightOf(first.windowUtc, zone) || date > lastNight) return@flatMap emptyList()
            Hrv.windows(records, p).filter { Hrv.nightOf(it.start, zone) == date }
        }
    }

    /** Its day has come and nothing was measured for a while; more data still changes it later. */
    private fun over(n: HrvStore.Night, end: Long, now: Long) =
        now >= n.date.atStartOfDay(n.zone).toEpochSecond() && now - end > 45 * 60

    suspend fun resend() {
        running.withLock { store.forgetWritten() }
        process()
    }

    fun mayWrite() = ctx.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED

    /** One record per night, because readers average all records of a day. Its id is the night's, so it is replaced, not doubled. */
    private suspend fun export(now: Long) {
        if (!exportOn() || !mayWrite()) return
        val changed = store.nights(LocalDate.EPOCH).filter { !it.dirty && it.rmssd != it.written }
        if (changed.isEmpty()) return
        val client = HealthConnectClient.getOrCreate(ctx)
        val (write, delete) = changed.partition { it.rmssd != null }
        for (chunk in write.chunked(100)) {
            client.insertRecords(
                chunk.map { n ->
                    // On the morning's date even if the last window ended before midnight
                    val time = Instant.ofEpochSecond(maxOf(n.end, n.date.atStartOfDay(n.zone).toEpochSecond()))
                    HeartRateVariabilityRmssdRecord(
                        time, n.zone.rules.getOffset(time), n.rmssd!!,
                        Metadata.autoRecorded(Device(type = Device.TYPE_WATCH), id(n.date), now),
                    )
                },
            )
            chunk.forEach { store.setWritten(it.date, it.rmssd) }
        }
        if (delete.isNotEmpty()) {
            client.deleteRecords(HeartRateVariabilityRmssdRecord::class, emptyList(), delete.map { id(it.date) })
            delete.forEach { store.setWritten(it.date, null) }
        }
    }

    private fun id(date: LocalDate) = "pebble-hrv-$date"

    // --- answers

    /** Windows of the range with their quality, the nights and the trend. [asleep]: whether the watch recorded sleep then. */
    suspend fun show(start: Long, end: Long, asleep: (Long, Long) -> Boolean): JSONObject {
        process()
        val p = params()
        val today = LocalDate.now(zone)
        val nights = store.nights(today.minusDays(p.rangeDays.toLong()))
        val trend = Hrv.trend(nights.filter { it.rmssd != null }.associate { it.date to it.rmssd!! }, today, p)
        return JSONObject()
            .put(
                "measurements",
                JSONArray(
                    store.windows(start, end).map { raw ->
                        val records = raw.mapNotNull(Hrv::parse)
                        val last = records.last()
                        JSONObject().put("start", records[0].windowUtc).put("requested", records[0].requested)
                            .put("ended", Hrv.ENDS.getOrElse(if (last.last) last.end else 0) { "reason ${last.end}" })
                            .put("intervals", records.sumOf { r -> r.intervals.count { it.rrMs > 0 } })
                            .put("lostRecords", last.seq + 1 - records.size)
                            .put("windows", JSONArray(Hrv.windows(records, p).map { describe(it).put("asleep", asleep(it.start, it.end)) }))
                    },
                ),
            )
            .put("nights", JSONArray(nights.filter { it.date >= Hrv.nightOf(start, zone) }.map(::describe)))
            .put(
                "trend",
                trend?.let {
                    JSONObject().put("nights", it.nights).put("rmssd", it.mean.round()).put("rangeNights", it.rangeNights)
                        .put("low", it.low?.round() ?: JSONObject.NULL).put("high", it.high?.round() ?: JSONObject.NULL).put("position", it.position)
                } ?: JSONObject.NULL,
            )
            .put("healthConnect", JSONObject().put("on", exportOn()).put("permission", mayWrite()).put("failure", failure ?: JSONObject.NULL))
    }

    private fun describe(w: Hrv.Window) = JSONObject().put("start", w.start).put("seconds", w.seconds).put("valid", w.valid)
        .put("rmssd", w.rmssd?.round() ?: JSONObject.NULL).put("irregular", w.irregular)
        .put("heartRate", w.meanRrMs?.let { (60_000 / it).round() } ?: JSONObject.NULL)
        .put("beats", w.beats).put("rejected", w.rejected).put("gaps", w.gaps).put("coveredSeconds", w.coveredSeconds.round())
        .put("medianConfidence", w.medianConfidence ?: JSONObject.NULL).put("minConfidence", w.minConfidence ?: JSONObject.NULL)
        .put("maxMotionMg", w.maxMotionMg).put("medianLateMs", w.medianLateMs)

    private fun describe(n: HrvStore.Night) = JSONObject().put("date", "${n.date}").put("windows", n.windows).put("valid", n.valid)
        .put("irregular", n.irregular).put("rmssd", n.rmssd?.round() ?: JSONObject.NULL).put("reason", n.reason ?: JSONObject.NULL)
        .put("inHealthConnect", n.written?.takeIf { it != HrvStore.UNKNOWN }?.round() ?: JSONObject.NULL)

    private fun Double.round() = Math.round(this * 10) / 10.0

    /** Every record as it came, one JSON line each; gap markers have rr 0 and their cause as confidence. */
    fun export(start: Long, end: Long, file: File): Int {
        var intervals = 0
        file.bufferedWriter().use { w ->
            for (raw in store.windows(start, end)) {
                for (r in raw.mapNotNull(Hrv::parse)) {
                    intervals += r.intervals.count { it.rrMs > 0 }
                    w.appendLine(
                        JSONObject().put("window", r.windowUtc).put("seq", r.seq).put("requested", r.requested)
                            .put("discontinuity", r.flags and Hrv.FLAG_DISCONTINUITY != 0)
                            .put("end", if (r.last) Hrv.ENDS.getOrElse(r.end) { "reason ${r.end}" } else JSONObject.NULL)
                            .put("offsetMs", r.offsetMs).put("frame", r.frame).put("motionMg", r.motionMg).put("sleepState", r.sleep)
                            .put("rr", JSONArray(r.intervals.map { it.rrMs })).put("confidence", JSONArray(r.intervals.map { it.confidence }))
                            .put("arrivalMs", JSONArray(r.intervals.map { it.arrivalMs })).toString(),
                    )
                }
            }
        }
        return intervals
    }

    companion object {
        const val PERMISSION = "android.permission.health.WRITE_HEART_RATE_VARIABILITY"
    }
}

/** The firmware's ActivityHRVSettings: start and end are minutes of the day, the battery is a percentage. */
data class HrvSchedule(val mode: String, val start: Int, val end: Int, val window: Int, val period: Int, val minBattery: Int) {
    fun hex(): String {
        require(mode in MODES) { "mode: one of ${MODES.joinToString()}" }
        require(start in 0..1439 && end in 0..1439) { "start and end are minutes of the day" }
        require(window in 1..1440 && period in window..1440) { "a window has 1 to 1440 minutes, and the period is not shorter" }
        require(minBattery in 0..100) { "battery is a percentage" }
        return littleEndian(MODES.indexOf(mode) to 1, start to 2, end to 2, window to 2, period to 2, minBattery to 1)
    }

    companion object {
        const val ID = "hrvPreferences"
        private val MODES = listOf("off", "on", "asleep")

        fun parse(hex: String): HrvSchedule? {
            val b = hex.chunked(2).map { it.toInt(16) }
            if (b.size != 10 || b[0] !in MODES.indices) return null
            fun u16(at: Int) = b[at] or (b[at + 1] shl 8)
            return HrvSchedule(MODES[b[0]], u16(1), u16(3), u16(5), u16(7), b[9])
        }
    }
}

/** The firmware's ActivityHRVRequest. */
object HrvRequest {
    const val ID = "hrvRequest"

    fun hex(utc: Long, minutes: Int): String {
        require(minutes in 0..60) { "1 to 60 minutes, 0 to stop" }
        return littleEndian(utc.toInt() to 4, minutes to 1)
    }
}

private fun littleEndian(vararg fields: Pair<Int, Int>) =
    fields.joinToString("") { (value, bytes) -> (0 until bytes).joinToString("") { "%02x".format(value shr 8 * it and 0xff) } }
