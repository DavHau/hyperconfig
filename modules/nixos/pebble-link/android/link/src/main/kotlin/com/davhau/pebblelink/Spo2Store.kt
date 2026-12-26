package com.davhau.pebblelink

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import io.rebble.libpebblecommon.health.parsers.Spo2Sample

/** Blood oxygen readings, which libpebble3 receives and has no column for. */
class Spo2Store(ctx: Context) : SQLiteOpenHelper(ctx, "pebble-link.db", null, 1) {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE spo2 (time INTEGER PRIMARY KEY, percent INTEGER NOT NULL, quality INTEGER NOT NULL)")
    }

    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) = Unit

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
