package com.davhau.pebblelink

import io.rebble.libpebblecommon.database.dao.WatchPreference
import io.rebble.libpebblecommon.database.entity.BoolWatchPref
import io.rebble.libpebblecommon.database.entity.ColorWatchPref
import io.rebble.libpebblecommon.database.entity.EnumWatchPref
import io.rebble.libpebblecommon.database.entity.HRMonitoringInterval
import io.rebble.libpebblecommon.database.entity.HealthGender
import io.rebble.libpebblecommon.database.entity.NumberWatchPref
import io.rebble.libpebblecommon.database.entity.QuickLaunchSetting
import io.rebble.libpebblecommon.database.entity.QuicklaunchWatchPref
import io.rebble.libpebblecommon.database.entity.QuietTimeSchedule
import io.rebble.libpebblecommon.database.entity.RgbColorWatchPref
import io.rebble.libpebblecommon.database.entity.ScheduleWatchPref
import io.rebble.libpebblecommon.database.entity.WatchPref
import io.rebble.libpebblecommon.database.entity.WatchPrefEnum
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import io.rebble.libpebblecommon.health.HealthSettings
import io.rebble.libpebblecommon.health.OverlayType
import kotlin.uuid.Uuid
import org.json.JSONObject

/** Watch settings as text. Reading and parsing are strict: a typo is an error, never a default. */
object SettingValues {
    fun accepts(p: WatchPref<*>): String = when (p) {
        is BoolWatchPref -> "true|false"
        is EnumWatchPref -> p.options.joinToString("|") { (it as Enum<*>).name }
        is NumberWatchPref -> "${p.min}..${p.max} ${p.unit}".trim()
        is RgbColorWatchPref -> "#rrggbb"
        is QuicklaunchWatchPref -> "off|<app uuid>"
        is ScheduleWatchPref -> "HH:MM-HH:MM"
        is ColorWatchPref -> "colour name"
    }

    fun show(p: WatchPref<*>, v: Any?): String = when {
        v is WatchPrefEnum -> (v as Enum<*>).name
        v is QuickLaunchSetting -> if (v.enabled) v.uuid?.toString() ?: "on" else "off"
        v is QuietTimeSchedule -> v.encode()
        p is RgbColorWatchPref -> "#%06x".format((v as UInt).toInt() and 0xffffff)
        else -> v.toString()
    }

    fun parse(p: WatchPref<*>, text: String): WatchPreference<*> {
        fun bad(): Nothing = throw IllegalArgumentException("${p.id}: '$text' is not one of ${accepts(p)}")
        return when (p) {
            is BoolWatchPref -> WatchPreference(p, text.lowercase().toBooleanStrictOrNull() ?: bad())
            is EnumWatchPref -> WatchPreference(
                p, p.options.firstOrNull { (it as Enum<*>).name.equals(text, true) || it.displayName.equals(text, true) } ?: bad(),
            )
            is NumberWatchPref -> WatchPreference(p, text.toLongOrNull()?.takeIf { it in p.min..p.max } ?: bad())
            is RgbColorWatchPref -> WatchPreference(
                p, text.takeIf { Regex("#[0-9a-fA-F]{6}").matches(it) }?.drop(1)?.toUInt(16) ?: bad(),
            )
            is QuicklaunchWatchPref -> WatchPreference(
                p,
                if (text == "off") QuickLaunchSetting(false, null)
                else QuickLaunchSetting(true, runCatching { Uuid.parse(text) }.getOrNull() ?: bad()),
            )
            is ScheduleWatchPref -> WatchPreference(p, QuietTimeSchedule.parse(text) ?: bad())
            is ColorWatchPref -> bad()
        }
    }
}

object HealthValues {
    fun show(s: HealthSettings): JSONObject = JSONObject()
        .put("heightMm", s.heightMm.toInt()).put("weightDag", s.weightDag.toInt()).put("ageYears", s.ageYears)
        .put("gender", s.gender.name).put("imperialUnits", s.imperialUnits)
        .put("trackingEnabled", s.trackingEnabled).put("activityInsightsEnabled", s.activityInsightsEnabled)
        .put("sleepInsightsEnabled", s.sleepInsightsEnabled)
        .put("hrmEnabled", s.hrmEnabled).put("hrmMeasurementInterval", s.hrmMeasurementInterval.name)
        .put("hrmActivityTrackingEnabled", s.hrmActivityTrackingEnabled)
        .put("restingHr", s.restingHr.toInt()).put("elevatedHr", s.elevatedHr.toInt()).put("maxHr", s.maxHr.toInt())
        .put("hrZone1Threshold", s.hrZone1Threshold.toInt()).put("hrZone2Threshold", s.hrZone2Threshold.toInt())
        .put("hrZone3Threshold", s.hrZone3Threshold.toInt())

    fun merge(s: HealthSettings, v: JSONObject): HealthSettings {
        val known = show(s)
        v.keys().forEach { require(known.has(it)) { "no such health setting: $it (${known.keys().asSequence().joinToString()})" } }
        fun flag(k: String) = if (v.has(k)) v.get(k).toString().toBooleanStrict() else known.getBoolean(k)
        fun number(k: String) = if (v.has(k)) v.get(k).toString().toInt() else known.getInt(k)
        fun short(k: String): Short {
            val n = number(k)
            require(n in 0..Short.MAX_VALUE) { "$k: $n is out of range" }
            return n.toShort()
        }
        fun <E : Enum<E>> choice(k: String, all: List<E>, now: E): E =
            if (!v.has(k)) now
            else all.firstOrNull { it.name.equals(v.get(k).toString(), true) }
                ?: throw IllegalArgumentException("$k: one of ${all.joinToString("|") { it.name }}")
        return s.copy(
            heightMm = short("heightMm"), weightDag = short("weightDag"), ageYears = number("ageYears"),
            gender = choice("gender", HealthGender.entries, s.gender), imperialUnits = flag("imperialUnits"),
            trackingEnabled = flag("trackingEnabled"), activityInsightsEnabled = flag("activityInsightsEnabled"),
            sleepInsightsEnabled = flag("sleepInsightsEnabled"), hrmEnabled = flag("hrmEnabled"),
            hrmMeasurementInterval = choice("hrmMeasurementInterval", HRMonitoringInterval.entries, s.hrmMeasurementInterval),
            hrmActivityTrackingEnabled = flag("hrmActivityTrackingEnabled"),
            restingHr = short("restingHr"), elevatedHr = short("elevatedHr"), maxHr = short("maxHr"),
            hrZone1Threshold = short("hrZone1Threshold"), hrZone2Threshold = short("hrZone2Threshold"),
            hrZone3Threshold = short("hrZone3Threshold"),
        )
    }

    fun sessionKind(type: Int): String = OverlayType.fromValue(type)?.name ?: "type$type"
}

object WorkoutRules {
    /** The pauses in order, or an error. */
    fun check(start: Long, end: Long, now: Long, pauses: List<WorkoutPause>): List<WorkoutPause> {
        require(end > start) { "the end is not after the start" }
        require(end <= now) { "the end is in the future" }
        require(end - start <= 24 * 3600) { "a workout has at most a day" }
        val sorted = pauses.sortedBy { it.start }
        var at = start
        for (p in sorted) {
            require(p.start >= at && p.end > p.start && p.end <= end) { "pause ${p.start} to ${p.end} is empty, outside the workout or over another one" }
            at = p.end
        }
        return sorted
    }
}

/** Refuses what could leave the watch without a way back. */
object FlashRules {
    class File(val type: String, val board: String, val version: String?)

    fun check(files: List<File>, board: String, recovery: String?, inRecovery: Boolean, battery: Int?) {
        require(files.isNotEmpty()) { "no firmware in this file" }
        require(files.all { it.type == "normal" }) { "refused: this file replaces the recovery firmware, the only way back from a bad flash" }
        require(files.all { it.board == board }) { "refused: built for ${files.map { it.board }.distinct()}, the watch is $board" }
        require(inRecovery || recovery != null) { "refused: the watch reports no recovery firmware" }
        // Recovery reports no battery, and a watch stuck there must stay repairable.
        // An emulator has none either: the level comes over Bluetooth. No real watch has a qemu board.
        require(inRecovery || battery != null || board.startsWith("qemu_")) { "refused: the watch has not reported its battery yet" }
        require(battery == null || battery >= 30) { "refused: watch battery at $battery %, charge it to 30 % first" }
        require(files.all { it.version != null }) { "refused: the file names no version" }
    }
}

object RawProtocol {
    /** Firmware and app transfers and resets have commands of their own, with their checks. */
    private val refused = mapOf(0xbeef to "file transfer", 2003 to "reset", 5001 to "factory registry", 0 to "recovery")

    fun endpoint(frame: ByteArray): Int = (frame[2].toInt() and 0xff shl 8) or (frame[3].toInt() and 0xff)

    fun parse(hex: String): ByteArray {
        require(hex.length % 2 == 0 && hex.length >= 8 && hex.all { it.isDigit() || it.lowercaseChar() in 'a'..'f' }) { "a frame is hex: length, endpoint, payload" }
        val frame = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val length = (frame[0].toInt() and 0xff shl 8) or (frame[1].toInt() and 0xff)
        require(length == frame.size - 4) { "the frame says $length payload bytes but has ${frame.size - 4}" }
        refused[endpoint(frame)]?.let { throw IllegalArgumentException("refused endpoint ${endpoint(frame)} ($it)") }
        return frame
    }
}

fun mergeJson(base: JSONObject, patch: JSONObject): JSONObject {
    patch.keys().forEach { k ->
        require(base.has(k)) { "unknown setting $k (one of ${base.keys().asSequence().joinToString()})" }
        val new = patch.get(k)
        val old = base.get(k)
        base.put(k, if (new is JSONObject && old is JSONObject) mergeJson(old, new) else new)
    }
    return base
}
