package com.davhau.pebblelink

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteOpenHelper
import android.util.Log
import java.io.File
import java.time.LocalDate
import java.time.ZoneId

/**
 * The watch's beat interval records as they came, and what was computed from them per night.
 * Outside Android's backup: a year is some 60 MB, and an app beyond 25 MB loses its whole backup.
 */
class HrvStore(ctx: Context) : SQLiteOpenHelper(ctx, File(ctx.noBackupFilesDir, "pebble-link-hrv.db").path, null, 2) {
    override fun onCreate(db: SQLiteDatabase) {
        // `window` is a keyword
        db.execSQL("CREATE TABLE record (start INTEGER, seq INTEGER, data BLOB NOT NULL, PRIMARY KEY (start, seq)) WITHOUT ROWID")
        // Where the phone was then: a night must not move to another day when it is computed again elsewhere
        db.execSQL("CREATE TABLE zone (start INTEGER PRIMARY KEY, id TEXT NOT NULL)")
        // Counts changes, so that a computation cannot mark data as done that came while it ran
        db.execSQL(
            "CREATE TABLE night (date TEXT PRIMARY KEY, zone TEXT NOT NULL, revision INTEGER NOT NULL, computed INTEGER NOT NULL, " +
                "windows INTEGER, valid INTEGER, irregular INTEGER, rmssd REAL, reason TEXT, end INTEGER, written REAL)",
        )
        createRaw(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) {
        if (old < 2) {
            createRaw(db)
            // Windows of the first record version count no longer
            db.execSQL("UPDATE night SET revision = revision + 1")
        }
    }

    private fun createRaw(db: SQLiteDatabase) =
        db.execSQL("CREATE TABLE raw (start INTEGER, seq INTEGER, data BLOB NOT NULL, PRIMARY KEY (start, seq)) WITHOUT ROWID")

    /** Samples of a capture, a few hundred KB each: kept for a month. False as in [add]. */
    fun addRaw(data: ByteArray): Boolean = try {
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (at in 0..data.size - Hrv.RAW_RECORD_SIZE step Hrv.RAW_RECORD_SIZE) {
                val bytes = data.copyOfRange(at, at + Hrv.RAW_RECORD_SIZE)
                val r = Hrv.parseRaw(bytes)
                if (r == null) {
                    Log.w("pebble-link", "unknown PPG record")
                    continue
                }
                db.execSQL("INSERT OR IGNORE INTO raw (start, seq, data) VALUES (?, ?, ?)", arrayOf<Any>(r.windowUtc, r.seq, bytes))
            }
            db.execSQL("DELETE FROM raw WHERE start < ?", arrayOf<Any>(System.currentTimeMillis() / 1000 - 30 * 86400))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        true
    } catch (e: SQLiteException) {
        Log.e("pebble-link", "PPG samples not stored", e)
        false
    }

    /** Records of the captures that started in the range, in order. */
    fun raw(start: Long, end: Long): List<Hrv.RawRecord> = readableDatabase.rawQuery(
        "SELECT data FROM raw WHERE start >= ? AND start < ? ORDER BY start, seq", arrayOf("$start", "$end"),
    ).use { c -> buildList { while (c.moveToNext()) Hrv.parseRaw(c.getBlob(0))?.let(::add) } }

    /** False when the records could not be stored: the watch must keep them then. Repeated ones change nothing. */
    fun add(data: ByteArray): Boolean = try {
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (at in 0..data.size - Hrv.RECORD_SIZE step Hrv.RECORD_SIZE) {
                val bytes = data.copyOfRange(at, at + Hrv.RECORD_SIZE)
                val r = Hrv.parse(bytes)
                if (r == null) {
                    // A newer firmware's layout; keeping it on the watch would only fill it up
                    Log.w("pebble-link", "unknown HRV record")
                    continue
                }
                val new = db.insertWithOnConflict(
                    "record", null,
                    ContentValues().apply {
                        put("start", r.windowUtc)
                        put("seq", r.seq)
                        put("data", bytes)
                    },
                    SQLiteDatabase.CONFLICT_IGNORE,
                )
                if (new == -1L) {
                    if (!known(db, r, bytes)) Log.w("pebble-link", "HRV record ${r.windowUtc}/${r.seq} differs from the stored one")
                    continue
                }
                db.execSQL("INSERT OR IGNORE INTO zone (start, id) VALUES (?, ?)", arrayOf<Any>(r.windowUtc, ZoneId.systemDefault().id))
                val zone = zone(db, r.windowUtc)
                if (!r.requested) changed(db, Hrv.nightOf(r.windowUtc + r.offsetMs / 1000, zone), zone)
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        true
    } catch (e: SQLiteException) {
        Log.e("pebble-link", "HRV records not stored", e)
        false
    }

    private fun known(db: SQLiteDatabase, r: Hrv.Record, bytes: ByteArray) = db.rawQuery(
        "SELECT data FROM record WHERE start = ? AND seq = ?", arrayOf("${r.windowUtc}", "${r.seq}"),
    ).use { it.moveToFirst() && it.getBlob(0).contentEquals(bytes) }

    private fun zone(db: SQLiteDatabase, start: Long): ZoneId = db.rawQuery("SELECT id FROM zone WHERE start = ?", arrayOf("$start")).use {
        if (it.moveToFirst()) runCatching { ZoneId.of(it.getString(0)) }.getOrDefault(ZoneId.systemDefault()) else ZoneId.systemDefault()
    }

    fun zone(start: Long): ZoneId = zone(readableDatabase, start)

    private fun changed(db: SQLiteDatabase, date: LocalDate, zone: ZoneId) {
        db.execSQL("INSERT OR IGNORE INTO night (date, zone, revision, computed) VALUES (?, ?, 0, 0)", arrayOf("$date", zone.id))
        db.execSQL("UPDATE night SET revision = revision + 1 WHERE date = ?", arrayOf("$date"))
    }

    /** After a change of the rules: every night again. */
    fun changedAll() = writableDatabase.execSQL("UPDATE night SET revision = revision + 1")

    /** Watch windows that started in the range, each with its records in order. */
    fun windows(start: Long, end: Long): List<List<ByteArray>> = readableDatabase.rawQuery(
        "SELECT start, data FROM record WHERE start >= ? AND start < ? ORDER BY start, seq", arrayOf("$start", "$end"),
    ).use { c ->
        val out = linkedMapOf<Long, MutableList<ByteArray>>()
        while (c.moveToNext()) out.getOrPut(c.getLong(0)) { mutableListOf() } += c.getBlob(1)
        out.values.toList()
    }

    class Night(val date: LocalDate, val zone: ZoneId, val revision: Long, val dirty: Boolean, val windows: Int, val valid: Int, val irregular: Int, val rmssd: Double?, val reason: String?, val end: Long, val written: Double?)

    fun nights(from: LocalDate): List<Night> = readableDatabase.rawQuery(
        "SELECT date, zone, revision, computed, windows, valid, irregular, rmssd, reason, end, written FROM night WHERE date >= ? ORDER BY date", arrayOf("$from"),
    ).use { c ->
        fun real(i: Int) = if (c.isNull(i)) null else c.getDouble(i)
        buildList {
            while (c.moveToNext()) {
                add(
                    Night(
                        LocalDate.parse(c.getString(0)), runCatching { ZoneId.of(c.getString(1)) }.getOrDefault(ZoneId.systemDefault()),
                        c.getLong(2), c.getLong(3) != c.getLong(2), c.getInt(4), c.getInt(5), c.getInt(6),
                        real(7), c.getString(8), c.getLong(9), real(10),
                    ),
                )
            }
        }
    }

    /** [revision]: as read before the records were; null while the night still goes on. */
    fun update(n: Hrv.Night, revision: Long?) {
        writableDatabase.update(
            "night",
            ContentValues().apply {
                if (revision != null) put("computed", revision)
                put("windows", n.windows)
                put("valid", n.valid)
                put("irregular", n.irregular)
                put("rmssd", n.rmssd)
                put("reason", n.reason)
                put("end", n.end)
            },
            "date = ?", arrayOf("${n.date}"),
        )
    }

    /** Bring every night into Health Connect again; the records have stable ids. */
    fun forgetWritten() = writableDatabase.execSQL(
        "UPDATE night SET written = $UNKNOWN WHERE written IS NOT NULL OR rmssd IS NOT NULL",
    )

    /** What Health Connect holds for the night now. */
    fun setWritten(date: LocalDate, value: Double?) {
        writableDatabase.update("night", ContentValues().apply { put("written", value) }, "date = ?", arrayOf("$date"))
    }

    companion object {
        /** In `written`: Health Connect may hold any value or none. */
        const val UNKNOWN = -1.0
    }
}
