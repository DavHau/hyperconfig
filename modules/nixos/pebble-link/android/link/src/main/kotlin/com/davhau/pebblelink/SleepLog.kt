package com.davhau.pebblelink

/** The firmware's AlgMinuteSleepLog (activity_algorithm.h). Its tools/activity/sleep_replay.py reads these names, as JSON. */
object SleepLog {
    const val SIZE = 15
    private const val KEPT_EPOCHS = 16
    private val flags = listOf(
        "valid", "inactive", "used", "started", "charger", "offWrist", "armMoves", "definitelyNotWorn",
        "notWorn", "reset", "tracked", "scored", "asleep",
    )
    private val ends = listOf("none", "kept", "too short", "not worn", "restless")

    fun parse(b: ByteArray): Map<String, Any>? {
        if (b.size < SIZE) return null
        fun byte(i: Int) = b[i].toInt() and 0xff
        val bits = byte(0) or (byte(1) shl 8)
        val changes = (0 until minOf(byte(2), KEPT_EPOCHS)).map { (byte(3 + it / 2) shr (4 * (it % 2))) and 0xf }
        return buildMap {
            flags.forEachIndexed { i, name -> put(name, bits shr i and 1 == 1) }
            put("end", ends.getOrElse(bits shr 13) { "unknown" })
            put("epochs", byte(2))
            put("angleChanges", changes)
            put("awakeMinutes", byte(11))
            put("candidateMinutes", byte(12) or (byte(13) shl 8))
            put("offWristMinutes", byte(14))
        }
    }
}
