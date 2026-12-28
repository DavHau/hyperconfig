package com.davhau.pebblelink

import android.content.Context
import android.database.SQLException
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.util.Log
import java.io.File

/**
 * How the watch's sleep detection saw each minute, as our firmware logs it with the minute's movement.
 * Kept for a year (some 14 MB) and outside Android's backup, like the heart beats.
 */
class SleepLogStore(ctx: Context) : SQLiteOpenHelper(ctx, File(ctx.noBackupFilesDir, "pebble-link-sleep.db").path, null, 1) {
    override fun onCreate(db: SQLiteDatabase) = db.execSQL("CREATE TABLE minute (time INTEGER PRIMARY KEY, data BLOB NOT NULL)")

    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) = Unit

    /** A minute can arrive again and is the same then. Losing one must not cost the health data it came with. */
    fun add(minutes: List<Pair<Long, ByteArray>>) {
        try {
            val db = writableDatabase
            db.beginTransaction()
            try {
                for ((time, data) in minutes) db.execSQL("INSERT OR REPLACE INTO minute (time, data) VALUES (?, ?)", arrayOf<Any>(time, data))
                db.execSQL("DELETE FROM minute WHERE time < ?", arrayOf<Any>(System.currentTimeMillis() / 1000 - 366 * 86400L))
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
        } catch (e: SQLException) {
            Log.e("pebble-link", "sleep log not stored", e)
        }
    }

    /** Empty when it cannot be read: the minutes are worth exporting without. */
    fun between(start: Long, end: Long): Map<Long, ByteArray> = try {
        readableDatabase.rawQuery(
            "SELECT time, data FROM minute WHERE time >= ? AND time < ? ORDER BY time", arrayOf("$start", "$end"),
        ).use { c -> buildMap { while (c.moveToNext()) put(c.getLong(0), c.getBlob(1)) } }
    } catch (e: SQLException) {
        Log.e("pebble-link", "sleep log not read", e)
        emptyMap()
    }
}
