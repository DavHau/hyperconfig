package com.davhau.pebblelink

import android.content.ContentValues
import android.content.Context
import android.database.SQLException
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.util.Log
import io.rebble.libpebblecommon.health.parsers.Spo2Sample
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import io.rebble.libpebblecommon.health.parsers.WorkoutPauses

/** What libpebble3 receives and has no column for: blood oxygen readings and the pauses of workouts. */
class ExtraHealthStore(ctx: Context) : SQLiteOpenHelper(ctx, "pebble-link.db", null, 2), WorkoutPauses {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE spo2 (time INTEGER PRIMARY KEY, percent INTEGER NOT NULL, quality INTEGER NOT NULL)")
        onUpgrade(db, 1, 2)
    }

    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) {
        // Times in epoch seconds; type and workout are the key of libpebble3's session
        db.execSQL(
            "CREATE TABLE workout (start INTEGER NOT NULL, type INTEGER NOT NULL, seconds INTEGER NOT NULL, " +
                "PRIMARY KEY (start, type))",
        )
        db.execSQL(
            "CREATE TABLE workout_pause (workout INTEGER NOT NULL, type INTEGER NOT NULL, start INTEGER NOT NULL, " +
                "\"end\" INTEGER NOT NULL, PRIMARY KEY (workout, type, start))",
        )
    }

    /** A workout can arrive again. libpebble3 keeps the longer one, and a corrected one shall keep its pauses. */
    override fun received(type: Int, startTime: Long, duration: Long, pauses: List<WorkoutPause>) {
        // An exception would cost every session of the batch
        try {
            val seconds = readableDatabase.rawQuery(
                "SELECT seconds FROM workout WHERE start = ? AND type = ?", arrayOf("$startTime", "$type"),
            ).use { c -> if (c.moveToNext()) c.getLong(0) else -1 }
            if (duration > seconds) put(type, startTime, duration, pauses)
        } catch (e: SQLException) {
            Log.e("PebbleLink", "pauses of a workout lost", e)
        }
    }

    fun put(type: Int, startTime: Long, duration: Long, pauses: List<WorkoutPause>) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.delete("workout_pause", "workout = ? AND type = ?", arrayOf("$startTime", "$type"))
            db.insertWithOnConflict(
                "workout", null,
                ContentValues().apply {
                    put("start", startTime)
                    put("type", type)
                    put("seconds", duration)
                },
                SQLiteDatabase.CONFLICT_REPLACE,
            )
            for (p in pauses) {
                db.insertWithOnConflict(
                    "workout_pause", null,
                    ContentValues().apply {
                        put("workout", startTime)
                        put("type", type)
                        put("start", p.start)
                        put("end", p.end)
                    },
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    override suspend fun get(type: Int, startTime: Long): List<WorkoutPause> = readableDatabase.rawQuery(
        "SELECT start, \"end\" FROM workout_pause WHERE workout = ? AND type = ? ORDER BY start", arrayOf("$startTime", "$type"),
    ).use { c -> buildList { while (c.moveToNext()) add(WorkoutPause(c.getLong(0), c.getLong(1))) } }

    fun add(s: Spo2Sample) {
        writableDatabase.insertWithOnConflict(
            "spo2", null,
            ContentValues().apply {
                put("time", s.timestamp)
                put("percent", s.percent)
                put("quality", s.quality)
            },
            SQLiteDatabase.CONFLICT_REPLACE,
        )
    }

    fun between(start: Long, end: Long): List<Spo2Sample> = readableDatabase.rawQuery(
        "SELECT time, percent, quality FROM spo2 WHERE time >= ? AND time < ? ORDER BY time", arrayOf("$start", "$end"),
    ).use { c -> buildList { while (c.moveToNext()) add(Spo2Sample(c.getLong(0), c.getInt(1), c.getInt(2))) } }
}
