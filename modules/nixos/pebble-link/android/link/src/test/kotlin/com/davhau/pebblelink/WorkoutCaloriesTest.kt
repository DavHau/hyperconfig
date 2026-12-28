package com.davhau.pebblelink

import io.rebble.libpebblecommon.database.entity.HRMonitoringInterval
import io.rebble.libpebblecommon.database.entity.HealthDataEntity
import io.rebble.libpebblecommon.database.entity.HealthGender
import io.rebble.libpebblecommon.database.entity.OverlayDataEntity
import io.rebble.libpebblecommon.health.HealthSettings
import io.rebble.libpebblecommon.health.OverlayType
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import kotlin.test.Test
import kotlin.test.assertEquals

class WorkoutCaloriesTest {
    private fun body(gender: HealthGender, dag: Int, mm: Int) = HealthSettings(
        heightMm = mm.toShort(), weightDag = dag.toShort(), trackingEnabled = true, activityInsightsEnabled = false,
        sleepInsightsEnabled = false, ageYears = 30, gender = gender, imperialUnits = false, hrmEnabled = true,
        hrmMeasurementInterval = HRMonitoringInterval.entries[0], hrmActivityTrackingEnabled = false, restingHr = 60, elevatedHr = 100,
        maxHr = 190, hrZone1Threshold = 130, hrZone2Threshold = 154, hrZone3Threshold = 172,
    )

    private val tallMale = body(HealthGender.Male, 7539, 1900)

    private fun minute(time: Long, bpm: Int, calories: Int = 0) = HealthDataEntity(time, 0, 0, 0, 0, 0, 0, calories, 0, bpm)

    private fun workout(active: Int, resting: Int) = OverlayDataEntity(1000, 1000, OverlayType.OpenWorkout.value, 0, resting, active, 0, 0)

    /** The values of the firmware's own test, test_activity_calculators__active_calories_from_hr. */
    @Test
    fun theFormulaIsTheFirmwares() {
        assertEquals(0, Calories.active(tallMale, 0, 60_000))
        assertEquals(0, Calories.active(tallMale, 140, 0))
        assertEquals(0, Calories.active(tallMale, 60, 60_000))
        assertEquals(11_723, Calories.active(tallMale, 140, 60_000))
        assertEquals(14_739, Calories.active(tallMale, 160, 60_000))
        assertEquals(7_210, Calories.active(body(HealthGender.Female, 7539, 1900), 140, 60_000))
        assertEquals(10_626, Calories.active(body(HealthGender.Male, 4536, 1620), 140, 60_000))
        assertEquals(8_446, Calories.active(body(HealthGender.Female, 4536, 1620), 140, 60_000))
    }

    @Test
    fun anEstimateLeavesOutPauses() {
        val minutes = List(12) { minute(960 + it * 60L, if (it == 5) 0 else 140) }
        val whole = Calories.estimate(tallMale, Calories.parts(1020, 1620, emptyList()), minutes)
        // 9 of 10 minutes had a heart rate; 1796.4 kcal a day at rest
        assertEquals(Calories.Estimate(106, 12, 10, 9), whole)
        val paused = Calories.estimate(tallMale, Calories.parts(1020, 1620, listOf(WorkoutPause(1050, 1230))), minutes)
        // 420 s of 600, of them 60 without a heart rate
        assertEquals(70, paused.activeKcal)
        assertEquals(9, paused.restingKcal)
        // Steps where they give more, never both
        assertEquals(200, Calories.estimate(tallMale, Calories.parts(1020, 1620, emptyList()), minutes.map { it.copy(activeGramCalories = 20_000) }).activeKcal)
    }

    @Test
    fun eachPartBetweenPausesGetsItsShare() {
        val s = WorkoutCalories.shares(workout(300, 100), listOf(WorkoutPause(1700, 1900), WorkoutPause(1100, 1300)))
        assertEquals(listOf(1000L to 1100L, 1300L to 1700L, 1900L to 2000L), s.map { it.start to it.end })
        assertEquals(listOf(50.0, 200.0, 50.0), s.map { Math.round(it.active * 1000) / 1000.0 })
        assertEquals(400.0, s.sumOf { it.total }, 1e-9)
        assertEquals(emptyList(), WorkoutCalories.shares(workout(0, 0), emptyList()))
        // Pauses at the edges, over each other and beyond the end leave no empty part
        assertEquals(
            listOf(1100L to 1200L, 1500L to 1800L),
            WorkoutCalories.shares(workout(1, 1), listOf(WorkoutPause(1000, 1100), WorkoutPause(1200, 1400), WorkoutPause(1300, 1500), WorkoutPause(1800, 2500)))
                .map { it.start to it.end },
        )
        assertEquals(emptyList(), WorkoutCalories.shares(workout(1, 1), listOf(WorkoutPause(900, 2100))))
    }
}
