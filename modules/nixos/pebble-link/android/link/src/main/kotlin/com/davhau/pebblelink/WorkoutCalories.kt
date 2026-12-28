package com.davhau.pebblelink

import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.records.ActiveCaloriesBurnedRecord
import androidx.health.connect.client.records.Record
import androidx.health.connect.client.records.TotalCaloriesBurnedRecord
import androidx.health.connect.client.records.metadata.Device
import androidx.health.connect.client.records.metadata.Metadata
import androidx.health.connect.client.units.Energy
import io.rebble.libpebblecommon.database.entity.HealthDataEntity
import io.rebble.libpebblecommon.database.entity.HealthGender
import io.rebble.libpebblecommon.database.entity.OverlayDataEntity
import io.rebble.libpebblecommon.health.HealthSettings
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import java.time.Instant
import java.time.ZoneId
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** The firmware's formulas (activity_calculators.c), in its whole numbers. Results are calories, 1000 to a kilocalorie. */
object Calories {
    /** Mifflin-St Jeor. */
    fun restingPerDay(s: HealthSettings): Long = 100L * s.weightDag + 625L * s.heightMm - 5000L * s.ageYears +
        when (s.gender) {
            HealthGender.Male -> 5000
            HealthGender.Female -> -161_000
            HealthGender.Other -> -78_000
        }

    /** Keytel 2005 from the heart rate, minus the resting part. */
    fun active(s: HealthSettings, bpm: Int, ms: Long): Long {
        if (bpm <= 0 || ms <= 0) return 0
        val male = -55_096_900 + 630_900L * bpm + 1988L * s.weightDag + 201_700L * s.ageYears
        val female = -20_402_200 + 447_200L * bpm - 1263L * s.weightDag + 74_000L * s.ageYears
        val kjPerMinuteE6 = when (s.gender) {
            HealthGender.Male -> male
            HealthGender.Female -> female
            HealthGender.Other -> (male + female) / 2
        }
        return maxOf(0, kjPerMinuteE6 * ms / 251_040_000 - restingPerDay(s) * ms / 86_400_000)
    }

    /** [heartRateMinutes] of [minutes] had a heart rate; the others count nothing, as on the watch. */
    data class Estimate(val activeKcal: Int, val restingKcal: Int, val minutes: Int, val heartRateMinutes: Int)

    fun resting(s: HealthSettings, activeSeconds: Long): Int = kcal((restingPerDay(s) * (activeSeconds / 60) + 720) / 1440)

    /** What the watch would have counted, from its records per minute instead of every reading. */
    fun estimate(s: HealthSettings, parts: List<LongRange>, minutes: List<HealthDataEntity>): Estimate {
        var heart = 0L
        var steps = 0L
        val used = minutes.mapNotNull { m ->
            val seconds = parts.sumOf { maxOf(0, minOf(it.last + 1, m.timestamp + 60) - maxOf(it.first, m.timestamp)) }
            if (seconds == 0L) return@mapNotNull null
            heart += active(s, m.heartRate, seconds * 1000)
            steps += m.activeGramCalories * seconds / 60
            m
        }
        // Like the workout service: whichever is larger, never both
        return Estimate(kcal(maxOf(heart, steps)), resting(s, parts.sumOf { it.last + 1 - it.first }), used.size, used.count { it.heartRate > 0 })
    }

    private fun kcal(calories: Long) = ((calories + 500) / 1000).toInt()

    /** The workout without its pauses, as seconds; `last` still belongs to the part. */
    fun parts(start: Long, end: Long, pauses: List<WorkoutPause>): List<LongRange> = buildList {
        var at = start
        for (p in pauses.sortedBy { it.start }) {
            if (minOf(p.start, end) > at) add(at until minOf(p.start, end))
            at = maxOf(at, p.end)
        }
        if (at < end) add(at until end)
    }
}

/**
 * Active and total calories of workouts for Health Connect, which otherwise shows a workout with an average person's resting
 * burn. A pause gets none, so there is a record for each part between pauses. Nothing else here writes calories (the minutes
 * go there as steps and heart rate only), so nothing counts twice.
 */
class WorkoutCalories(private val ctx: Context, private val store: ExtraHealthStore, private val exportOn: () -> Boolean) {
    private val running = Mutex()

    fun mayWrite() = PERMISSIONS.all { ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    fun missing() = exportOn() && !mayWrite()

    /**
     * Brings Health Connect in line and returns the first error. What is there already is left alone; a permission granted
     * later catches up. [load] runs under the lock, so a correction is never overwritten with what was read before it.
     */
    suspend fun export(load: suspend () -> List<OverlayDataEntity>): String? = withContext(Dispatchers.IO) {
        running.withLock {
            if (!exportOn() || !mayWrite()) return@withLock null
            var first: Exception? = null
            // Many in one call: Health Connect limits the calls of an app, and the first export is the whole history
            batches@ for (some in load().filterNot { upToDate(it) }.chunked(50)) {
                val alone = try {
                    write(some)
                    emptyList()
                } catch (e: IllegalArgumentException) {
                    // One of them is refused: the others shall not wait for it
                    if (some.size > 1) some else emptyList<OverlayDataEntity>().also { first = first ?: e }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Busy or over its limit: the next sync goes on
                    first = first ?: e
                    break@batches
                }
                for (w in alone) {
                    try {
                        write(listOf(w))
                    } catch (e: IllegalArgumentException) {
                        first = first ?: e
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        first = first ?: e
                        break@batches
                    }
                }
            }
            first?.let { Log.w("PebbleLink", "calories of a workout not written to Health Connect", it) }
            first?.toString()
        }
    }

    /** Also true for a workout without calories that never had any there. */
    suspend fun upToDate(w: OverlayDataEntity) = content(shares(w, store.get(w.type, w.startTime))) == (store.exported(w.type, w.startTime)?.content ?: "")

    private fun content(shares: List<Share>) = shares.joinToString(";")

    private suspend fun write(workouts: List<OverlayDataEntity>) {
        val parts = workouts.associateWith { shares(it, store.get(it.type, it.startTime)) }
        val before = workouts.associateWith { store.exported(it.type, it.startTime)?.parts ?: 0 }
        // First how many there may be: whatever happens in between, the next time removes what is too much
        for ((w, s) in parts) store.setExported(w.type, w.startTime, ExtraHealthStore.Exported("?", maxOf(before.getValue(w), s.size)))
        val client = HealthConnectClient.getOrCreate(ctx)
        // Same ids replace each other
        val records = parts.flatMap { (w, s) -> s.flatMapIndexed { i, share -> records(w, i, share) } }
        if (records.isNotEmpty()) client.insertRecords(records)
        val stale = parts.flatMap { (w, s) -> (s.size until before.getValue(w)).map { w to it } }
        if (stale.isNotEmpty()) {
            client.deleteRecords(ActiveCaloriesBurnedRecord::class, emptyList(), stale.map { (w, i) -> id(w, "active", i) })
            client.deleteRecords(TotalCaloriesBurnedRecord::class, emptyList(), stale.map { (w, i) -> id(w, "total", i) })
        }
        for ((w, s) in parts) store.setExported(w.type, w.startTime, ExtraHealthStore.Exported(content(s), s.size))
    }

    private fun records(w: OverlayDataEntity, i: Int, s: Share): List<Record> {
        val start = Instant.ofEpochSecond(s.start)
        val end = Instant.ofEpochSecond(s.end)
        val zone = ZoneId.systemDefault().rules
        fun metadata(kind: String) = Metadata.autoRecorded(Device(type = Device.TYPE_WATCH), id(w, kind, i), System.currentTimeMillis())
        return listOf(
            ActiveCaloriesBurnedRecord(start, zone.getOffset(start), end, zone.getOffset(end), Energy.kilocalories(s.active), metadata("active")),
            TotalCaloriesBurnedRecord(start, zone.getOffset(start), end, zone.getOffset(end), Energy.kilocalories(s.total), metadata("total")),
        )
    }

    private fun id(w: OverlayDataEntity, kind: String, part: Int) = "pebble-workout-${w.type}-${w.startTime}-$kind-$part"

    /** Kilocalories of one part. */
    data class Share(val start: Long, val end: Long, val active: Double, val total: Double)

    companion object {
        val PERMISSIONS = listOf(
            "android.permission.health.WRITE_ACTIVE_CALORIES_BURNED", "android.permission.health.WRITE_TOTAL_CALORIES_BURNED",
        )

        /** By length, as the watch keeps only the sum. None for a workout without calories. */
        fun shares(w: OverlayDataEntity, pauses: List<WorkoutPause>): List<Share> {
            val total = w.activeKiloCalories + w.restingKiloCalories
            if (total <= 0) return emptyList()
            val parts = Calories.parts(w.startTime, w.startTime + w.duration, pauses)
            val seconds = parts.sumOf { it.last + 1 - it.first }
            return parts.map {
                val share = (it.last + 1 - it.first).toDouble() / seconds
                Share(it.first, it.last + 1, w.activeKiloCalories * share, total * share)
            }
        }
    }
}
