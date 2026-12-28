package com.davhau.pebblelink

import android.Manifest
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.core.app.NotificationManagerCompat
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.records.ExerciseSessionRecord
import androidx.health.connect.client.time.TimeRangeFilter
import coredevices.pebble.health.HealthSyncTracker
import coredevices.pebble.health.PlatformHealthSync
import coredevices.pebble.health.afterHealthSync
import coredevices.util.CoreConfig
import coredevices.util.CoreConfigHolder
import io.rebble.libpebblecommon.LibPebbleConfig
import io.rebble.libpebblecommon.SystemAppIDs
import io.rebble.libpebblecommon.connection.CommonConnectedDevice
import io.rebble.libpebblecommon.connection.ConnectedPebbleDevice
import io.rebble.libpebblecommon.connection.ConnectedPebbleDeviceInRecovery
import io.rebble.libpebblecommon.connection.ConnectingPebbleDevice
import io.rebble.libpebblecommon.connection.KnownPebbleDevice
import io.rebble.libpebblecommon.connection.LibPebble
import io.rebble.libpebblecommon.connection.PebbleDevice
import io.rebble.libpebblecommon.connection.PebbleIdentifier
import io.rebble.libpebblecommon.connection.endpointmanager.FirmwareUpdateTrigger
import io.rebble.libpebblecommon.connection.endpointmanager.FirmwareUpdater.FirmwareUpdateStatus
import io.rebble.libpebblecommon.connection.endpointmanager.LastFirmwareUpdateStates
import io.rebble.libpebblecommon.database.dao.HealthDao
import io.rebble.libpebblecommon.database.dao.WatchPrefRealDao
import io.rebble.libpebblecommon.database.dao.WatchPreference
import io.rebble.libpebblecommon.database.entity.LockerAppPermissionType
import io.rebble.libpebblecommon.database.entity.MuteState
import io.rebble.libpebblecommon.database.entity.OverlayDataEntity
import io.rebble.libpebblecommon.database.asMillisecond
import io.rebble.libpebblecommon.database.entity.RAW_PREF_PREFIX
import io.rebble.libpebblecommon.database.entity.WatchPref
import io.rebble.libpebblecommon.database.entity.WatchPrefItem
import io.rebble.libpebblecommon.database.entity.rawPrefBytes
import io.rebble.libpebblecommon.datalogging.hrvSink
import io.rebble.libpebblecommon.health.parsers.WorkoutPause
import io.rebble.libpebblecommon.health.parsers.sleepLogSink
import io.rebble.libpebblecommon.health.parsers.spo2Sink
import io.rebble.libpebblecommon.health.parsers.workoutPauses
import io.rebble.libpebblecommon.database.entity.buildTimelineNotification
import io.rebble.libpebblecommon.di.LibPebbleKoinComponent
import io.rebble.libpebblecommon.disk.pbw.PbwApp
import io.rebble.libpebblecommon.disk.pbz.PbzFirmware
import io.rebble.libpebblecommon.health.HealthSettings
import io.rebble.libpebblecommon.locker.PermissionSetting
import io.rebble.libpebblecommon.packets.blobdb.TimelineIcon
import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.time.Clock
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlin.uuid.Uuid
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.transformLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.io.files.Path
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import org.json.JSONArray
import org.json.JSONObject
import org.koin.mp.KoinPlatform

private const val MAX_PBW = 32L * 1024 * 1024
private const val MAX_PBZ = 32L * 1024 * 1024
private const val MAX_APK = 400L * 1024 * 1024

/** What the server can ask for. Each command returns a JSON value or throws with a readable message. */
class Commands(private val ctx: Context, private val link: Link) {
    private val libPebble: LibPebble by lazy { KoinPlatform.getKoin().get() }
    private val koin get() = object : LibPebbleKoinComponent {}.getKoin()
    private val extra = ExtraHealthStore(ctx)
    private val sleepLog = SleepLogStore(ctx)
    private val coreConfig: CoreConfigHolder by lazy { KoinPlatform.getKoin().get() }
    // Not in the backup: a new phone has to adopt the watch itself.
    private val adopted = java.io.File(ctx.noBackupFilesDir, "pebble-link-adopted")
    private val json = Json { ignoreUnknownKeys = false; encodeDefaults = true }

    private val hrv = HrvLog(ctx) { KoinPlatform.getKoin().get<HealthSyncTracker>().enabled.value }

    private val calories = WorkoutCalories(ctx, extra) { KoinPlatform.getKoin().get<HealthSyncTracker>().enabled.value }

    init {
        spo2Sink = extra::add
        afterHealthSync = ::exportCalories
        sleepLogSink = sleepLog::add
        workoutPauses = extra
        hrvSink = hrv::add
    }

    /** Installs, flashes and screenshots share the watch's one transfer channel. */
    private val transfer = Mutex()

    suspend fun run(cmd: String, a: JSONObject, progress: (String) -> Unit): Any = when (cmd) {
        "status" -> status()
        "connect" -> connect(a.optString("watch"))
        "disconnect" -> disconnect()
        "watch.add-socket" -> addSocketWatch(a.getString("address"))
        "apps" -> apps()
        "app.install" -> transfer.withLock { install(a, progress) }
        "app.remove" -> remove(uuid(a))
        "app.start" -> start(uuid(a))
        "app.stop" -> { libPebble.stopApp(uuid(a)); JSONObject() }
        "app.permissions" -> permissions(uuid(a), a)
        "face.set" -> setFace(uuid(a))
        "settings.get" -> settings()
        "settings.set" -> setSettings(a.getJSONObject("values"))
        "health.settings" -> healthSettings(a.optJSONObject("values"))
        "health.connect" -> healthConnect(a)
        "health.export" -> healthExport(a)
        "workout.correct" -> correctWorkout(a)
        "hrv.schedule" -> hrvSchedule(a)
        "hrv.measure" -> hrvMeasure(a.getInt("minutes"), a.optBoolean("raw"))
        "hrv.show" -> hrvShow(a)
        "hrv.export" -> hrvExport(a)
        "hrv.rules" -> hrv.rules(a.optJSONObject("values"))
        "config" -> config(a.optJSONObject("values"))
        "screenshot" -> transfer.withLock { screenshot() }
        "logs" -> transfer.withLock { logs() }
        "coredump" -> transfer.withLock { coreDump(a.optBoolean("unread", true)) }
        "firmware.flash" -> transfer.withLock { flash(a, progress) }
        "notify" -> notify(a)
        "notifications" -> notifications(a.optInt("limit", 50).coerceIn(1, 500))
        "notification.apps" -> notificationApps(a)
        "protocol" -> protocol(a)
        "app.update" -> update(a, progress)
        "adb.recovery" -> link.adb.command(a)
        else -> error("unknown command $cmd (the phone app may be older than the server)")
    }

    // --- phone and connection

    private fun granted(p: String) = ctx.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    fun phoneInfo(): JSONObject {
        val pkg = ctx.packageManager.getPackageInfo(ctx.packageName, 0)
        val bluetoothGranted = Build.VERSION.SDK_INT < 31 ||
            granted(Manifest.permission.BLUETOOTH_CONNECT) && granted(Manifest.permission.BLUETOOTH_SCAN)
        return JSONObject()
            .put("package", ctx.packageName)
            .put("version", pkg.versionName)
            .put("versionCode", pkg.longVersionCodeCompat())
            .put("model", Build.MODEL)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("bootSeconds", SystemClock.elapsedRealtime() / 1000)
            .put("battery", ctx.getSystemService(BatteryManager::class.java).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY))
            .put("dozing", ctx.getSystemService(PowerManager::class.java).isDeviceIdleMode)
            .put("bluetooth", ctx.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true)
            .put(
                "missing",
                JSONArray().apply {
                    if (!bluetoothGranted) put("bluetooth permission")
                    if (!ctx.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(ctx.packageName)) put("battery exemption")
                    if (runCatching { calories.missing() }.getOrDefault(false)) put("permission to write calories to Health Connect")
                    if (ctx.packageName !in NotificationManagerCompat.getEnabledListenerPackages(ctx)) put("notification access")
                    if (Build.VERSION.SDK_INT >= 26 && !ctx.packageManager.canRequestPackageInstalls()) put("install permission (updates without a tap)")
                },
            )
    }

    @Suppress("DEPRECATION")
    private fun android.content.pm.PackageInfo.longVersionCodeCompat() =
        if (Build.VERSION.SDK_INT >= 28) longVersionCode else versionCode.toLong()

    private fun describe(w: PebbleDevice): JSONObject = JSONObject().apply {
        put("id", w.identifier.asString)
        put("name", w.displayName())
        put(
            "state",
            when (w) {
                is ConnectedPebbleDevice -> "connected"
                is ConnectedPebbleDeviceInRecovery -> "recovery"
                is ConnectingPebbleDevice -> "connecting"
                else -> "disconnected"
            },
        )
        w.connectionFailureInfo?.let { put("failure", "${it.reason} (${it.times}x)") }
        if (w is KnownPebbleDevice) {
            put("firmware", w.runningFwVersion)
            put("serial", w.serial)
            put("board", w.watchType.revision)
            put("lastConnected", w.lastConnected.epochSeconds)
        }
        if (w is CommonConnectedDevice) {
            put("battery", w.batteryLevel ?: JSONObject.NULL)
            put("recoveryFirmware", w.watchInfo.recoveryFwVersion?.stringVersion ?: JSONObject.NULL)
            put("platform", w.watchInfo.platform.watchType.codename)
            put("firmwareUpdate", firmwareState(w.firmwareUpdateState))
        }
        if (w is ConnectedPebbleDevice) put("runningApp", w.runningApp.value?.toString() ?: JSONObject.NULL)
    }

    private fun status() = JSONObject()
        .put("phone", phoneInfo())
        .put("watches", JSONArray(libPebble.watches.value.map(::describe)))
        .put("activeFace", libPebble.activeWatchface.value?.properties?.let {
            JSONObject().put("uuid", it.id.toString()).put("name", it.title)
        } ?: JSONObject.NULL)

    private fun connected(): ConnectedPebbleDevice =
        libPebble.watches.value.filterIsInstance<ConnectedPebbleDevice>().firstOrNull()
            ?: error(
                "the watch is not connected (" +
                    libPebble.watches.value.joinToString { "${it.displayName()}: ${describe(it).getString("state")}" }.ifEmpty { "no watch known" } + ")",
            )

    private suspend fun awaitConnected(seconds: Int): ConnectedPebbleDevice =
        withTimeoutOrNull(seconds.seconds) {
            libPebble.watches.first { l -> l.any { it is ConnectedPebbleDevice } }.filterIsInstance<ConnectedPebbleDevice>().first()
        } ?: connected()

    private suspend fun connect(name: String): JSONObject {
        // A bond made before this app had the Bluetooth permission is adopted here.
        libPebble.doStuffAfterPermissionsGranted()
        val known = withTimeoutOrNull(5.seconds) { libPebble.watches.first { l -> l.any { it is KnownPebbleDevice } } }
            ?: libPebble.watches.value
        val matches = known.filter {
            name.isEmpty() && it is KnownPebbleDevice || it.identifier.asString.equals(name, true) || it.displayName() == name
        }
        val watch = matches.singleOrNull()
            ?: error(if (matches.isEmpty()) "no such watch paired with this phone" else "several watches, name one: ${matches.joinToString { it.displayName() }}")
        if (watch !is ConnectedPebbleDevice) watch.connect()
        return describe(awaitConnected(60))
    }

    private fun disconnect(): JSONObject {
        libPebble.watches.value.filterIsInstance<CommonConnectedDevice>().forEach { it.disconnect() }
        return JSONObject()
    }

    /** A PebbleOS emulator instead of a watch: how the end-to-end test drives the release build. */
    private suspend fun addSocketWatch(address: String): JSONObject {
        libPebble.addQemuWatch(address, connect = true)
        return describe(awaitConnected(60))
    }

    /** Once after installation: a single watch Android already holds a bond with needs no tap. */
    suspend fun connectSingleBondedWatch() {
        if (adopted.exists()) return
        while (true) {
            libPebble.doStuffAfterPermissionsGranted()
            val known = withTimeoutOrNull(1.minutes) { libPebble.watches.first { l -> l.any { it is KnownPebbleDevice } } }
            if (known != null) {
                val watches = known.filterIsInstance<KnownPebbleDevice>()
                if (watches.size == 1 && known.none { it is CommonConnectedDevice }) watches.single().connect()
                adopted.createNewFile()
                return
            }
            delay(5.minutes)
        }
    }

    // --- apps and faces

    private fun uuid(a: JSONObject) = Uuid.parse(a.getString("uuid"))

    private suspend fun apps(): JSONArray {
        val active = libPebble.activeWatchface.value?.properties?.id
        return JSONArray(
            libPebble.getAllLockerBasicInfo().first().map {
                JSONObject()
                    .put("uuid", it.id.toString())
                    .put("name", it.title)
                    .put("type", it.type.code)
                    .put("developer", it.developerName)
                    .put("active", it.id == active)
                    .put("sha256", libPebble.cachedPbwSha256(it.id) ?: JSONObject.NULL)
            },
        )
    }

    private fun requestedPermissions(a: JSONObject): Map<LockerAppPermissionType, PermissionSetting> = buildMap {
        for ((key, type) in listOf("network" to LockerAppPermissionType.Network, "location" to LockerAppPermissionType.Location)) {
            if (a.has(key)) put(type, if (a.getBoolean(key)) PermissionSetting.Allow else PermissionSetting.Deny)
        }
    }

    private suspend fun install(a: JSONObject, progress: (String) -> Unit): JSONObject {
        val watch = awaitConnected(20)
        val file = link.download(a.getJSONObject("blob"), MAX_PBW)
        try {
            val info = PbwApp(Path(file.path)).info
            val id = Uuid.parse(info.uuid)
            progress("installing ${info.longName} ${info.versionLabel}")
            check(libPebble.sideloadAppWithPermissions(Path(file.path), requestedPermissions(a))) {
                "the app did not get onto the watch: not built for it, damaged, or the transfer timed out"
            }
            val running = awaitRunning(watch, id)
            return JSONObject()
                .put("uuid", id.toString())
                .put("name", info.longName)
                .put("version", info.versionLabel)
                .put("type", if (info.watchapp.watchface) "watchface" else "watchapp")
                .put("running", running)
        } finally {
            file.delete()
        }
    }

    private suspend fun awaitRunning(watch: ConnectedPebbleDevice, id: Uuid): Boolean =
        withTimeoutOrNull(30.seconds) { watch.runningApp.first { it == id } } != null

    private suspend fun remove(id: Uuid): JSONObject {
        check(libPebble.removeApp(id)) { "no such app: $id" }
        return JSONObject().put("uuid", id.toString())
    }

    private suspend fun start(id: Uuid): JSONObject {
        val watch = awaitConnected(20)
        checkNotNull(libPebble.getLockerApp(id).first()) { "no such app: $id" }
        if (!libPebble.waitUntilAppSyncedToWatch(id, watch.identifier, 2.seconds)) {
            // Beyond the number of apps kept on the watch: move it to the front.
            libPebble.setAppOrder(id, 0)
            check(libPebble.waitUntilAppSyncedToWatch(id, watch.identifier, 30.seconds)) { "the app did not sync to the watch" }
        }
        libPebble.launchApp(id)
        check(awaitRunning(watch, id)) { "the watch did not start the app" }
        return JSONObject().put("uuid", id.toString()).put("running", true)
    }

    private suspend fun setFace(id: Uuid): JSONObject {
        val app = checkNotNull(libPebble.getLockerApp(id).first()) { "no such app: $id" }
        require(app.properties.type.code == "watchface") { "${app.properties.title} is not a watchface" }
        val out = start(id)
        withTimeoutOrNull(5.seconds) { libPebble.activeWatchface.first { it?.properties?.id == id } }
            ?: error("the watch shows it, but it was not stored as the active face")
        return out.put("name", app.properties.title)
    }

    private suspend fun permissions(id: Uuid, a: JSONObject): JSONObject {
        requestedPermissions(a).forEach { (type, setting) -> libPebble.setWatchappPermission(id, type, setting) }
        return JSONObject().apply {
            for (type in LockerAppPermissionType.entries) put(type.name.lowercase(), libPebble.isWatchappPermissionGranted(id, type))
        }
    }

    // --- settings

    private suspend fun settings(): JSONArray {
        val known = libPebble.watchPrefs.first().map { p ->
            JSONObject()
                .put("id", p.pref.id)
                .put("name", p.pref.displayName)
                .put("value", p.text())
                .put("default", p.value == null)
                .put("accepts", SettingValues.accepts(p.pref))
        }
        // Reported by the watch, unknown to libpebble3: raw bytes.
        val raw = koin.get<WatchPrefRealDao>().getAllFlow().first().filter { WatchPref.from(it.id) == null }.map {
            JSONObject().put("id", it.id).put("name", it.id).put("value", it.value).put("default", false).put("accepts", "hex:<bytes>")
        }
        return JSONArray(known + raw)
    }

    private fun <T> WatchPreference<T>.text() = SettingValues.show(pref, valueOrDefault())

    private suspend fun setSettings(values: JSONObject): JSONObject {
        val changes = mutableListOf<WatchPreference<*>>()
        val raw = mutableListOf<WatchPrefItem>()
        for (id in values.keys()) {
            val text = values.get(id).toString()
            val pref = WatchPref.from(id)
            when {
                pref != null -> changes += SettingValues.parse(pref, text)
                rawPrefBytes(text) != null -> raw += WatchPrefItem(id, text.lowercase(), Clock.System.now().asMillisecond())
                else -> error("no such setting: $id (one unknown to the app takes ${RAW_PREF_PREFIX}<bytes>)")
            }
        }
        changes.forEach { libPebble.setWatchPref(it) }
        raw.forEach { koin.get<WatchPrefRealDao>().insertOrReplace(it) }
        val out = JSONObject()
        for (c in changes) {
            withTimeoutOrNull(5.seconds) {
                libPebble.watchPrefs.first { all -> all.any { it.pref == c.pref && it.value == c.value } }
            } ?: error("${c.pref.id} was not stored")
            out.put(c.pref.id, c.text())
        }
        raw.forEach { out.put(it.id, it.value) }
        // Set without a watch it stays queued, as in the app itself.
        return JSONObject().put("values", out).put("onWatch", settingsSynced(changes.map { it.pref.id }.toSet() + raw.map { it.id }))
    }

    private suspend fun settingsSynced(ids: Set<String>): Boolean {
        val watch = libPebble.watches.value.filterIsInstance<ConnectedPebbleDevice>().firstOrNull() ?: return false
        val dao = koin.get<WatchPrefRealDao>()
        return withTimeoutOrNull(15.seconds) {
            dao.dirtyRecordsForWatchInsert(watch.identifier.asString, Clock.System.now().toEpochMilliseconds())
                .first { dirty -> dirty.none { it.record.id in ids } }
        } != null
    }

    private suspend fun healthSettings(values: JSONObject?): JSONObject {
        val current = libPebble.healthSettings.first()
        if (values == null || values.length() == 0) return HealthValues.show(current)
        // On its first connection the watch sends its own values, which can land on top of ours: merge and write again.
        var changed: HealthSettings = HealthValues.merge(current, values)
        repeat(4) {
            libPebble.updateHealthSettings(changed)
            withTimeoutOrNull(3.seconds) { libPebble.healthSettings.first { it == changed } }
            delay(1.seconds)
            val now = libPebble.healthSettings.first()
            changed = HealthValues.merge(now, values)
            if (now == changed) return HealthValues.show(now)
        }
        error("health settings were not stored")
    }

    /** Settings of the phone app itself: libpebble (Bluetooth, sync, notifications) and the app. */
    private fun config(values: JSONObject?): JSONObject {
        if (values != null) {
            val unknown = values.keys().asSequence().filter { it != "watch" && it != "app" }.toList()
            require(unknown.isEmpty()) { "unknown section: $unknown (use watch or app)" }
            values.optJSONObject("watch")?.let {
                libPebble.updateConfig(patched(LibPebbleConfig.serializer(), libPebble.config.value, it))
            }
            values.optJSONObject("app")?.let {
                coreConfig.update(patched(CoreConfig.serializer(), coreConfig.config.value, it))
            }
        }
        return JSONObject()
            .put("watch", JSONObject(json.encodeToString(LibPebbleConfig.serializer(), libPebble.config.value)))
            .put("app", JSONObject(json.encodeToString(CoreConfig.serializer(), coreConfig.config.value)))
    }

    private fun <T> patched(s: KSerializer<T>, current: T, patch: JSONObject): T =
        json.decodeFromString(s, mergeJson(JSONObject(json.encodeToString(s, current)), patch).toString())

    // --- data

    private suspend fun healthExport(a: JSONObject): JSONObject {
        val now = System.currentTimeMillis() / 1000
        val start = a.optLong("start", now - TimeUnit.DAYS.toSeconds(7))
        val end = a.optLong("end", now)
        val watch = libPebble.watches.value.filterIsInstance<ConnectedPebbleDevice>().firstOrNull()
        // Fresh data first; without a watch the phone's store still answers.
        val synced = a.optBoolean("sync", true) && watch != null && syncHealth(watch, a.optBoolean("full"))
        val file = link.tempFile()
        try {
            file.bufferedWriter().use { w ->
                w.appendLine(JSONObject().put("type", "meta").put("start", start).put("end", end).put("synced", synced).put("exported", now).toString())
                // By the day: a year of minutes does not fit in memory. No day long after today, whatever end says.
                val last = minOf(end, now + TimeUnit.DAYS.toSeconds(1))
                for (from in start until last step TimeUnit.DAYS.toSeconds(1)) {
                    val to = minOf(from + TimeUnit.DAYS.toSeconds(1), last)
                    val sleep = sleepLog.between(from, to)
                    for (m in libPebble.getHealthDataForRange(from, to)) {
                        w.appendLine(
                            JSONObject().put("type", "minute").put("time", m.timestamp).put("steps", m.steps)
                                .put("heartRate", m.heartRate).put("heartRateZone", m.heartRateZone).put("heartRateWeight", m.heartRateWeight)
                                .put("activeMinutes", m.activeMinutes).put("distanceCm", m.distanceCm)
                                .put("restingGramCalories", m.restingGramCalories).put("activeGramCalories", m.activeGramCalories)
                                .put("orientation", m.orientation).put("intensity", m.intensity).put("light", m.lightIntensity)
                                .put("sleep", sleep[m.timestamp]?.let(SleepLog::parse)?.let(::JSONObject)).toString(),
                        )
                    }
                }
                for (o in extra.between(start, end)) {
                    w.appendLine(JSONObject().put("type", "spo2").put("time", o.timestamp).put("percent", o.percent).put("quality", o.quality).toString())
                }
                val sessions = libPebble.getSleepEntries(start, end) + libPebble.getActivitySessions(start, end)
                for (s in sessions.distinctBy { it.startTime to it.type }) {
                    w.appendLine(
                        JSONObject().put("type", "session").put("kind", HealthValues.sessionKind(s.type)).put("time", s.startTime)
                            .put("seconds", s.duration).put("steps", s.steps).put("distanceCm", s.distanceCm)
                            .put("activeKiloCalories", s.activeKiloCalories).put("restingKiloCalories", s.restingKiloCalories)
                            .put("caloriesEstimated", extra.estimated(s.type, s.startTime))
                            .put("pauses", showPauses(extra.get(s.type, s.startTime))).toString(),
                    )
                }
            }
            val latest = libPebble.getLatestHeartRateReading()
            val total = libPebble.getTotalHealthData(start, end)
            return JSONObject()
                .put("blob", link.upload(file, "health.jsonl"))
                .put("synced", synced)
                .put("steps", total?.steps ?: 0)
                .put("averageHeartRate", libPebble.getAverageHeartRate(start, end) ?: JSONObject.NULL)
                .put("latestHeartRate", latest?.let { JSONObject().put("bpm", it.bpm).put("time", it.timestampEpochSec) } ?: JSONObject.NULL)
        } finally {
            file.delete()
        }
    }

    /** True when the watch answered; records follow only if it has new ones, so their wait is short. */
    private suspend fun syncHealth(watch: ConnectedPebbleDevice, full: Boolean): Boolean = coroutineScope {
        val records = async(start = CoroutineStart.UNDISPATCHED) { libPebble.healthDataUpdated.first() }
        val answered = watch.requestHealthData(full)
        if (answered) withTimeoutOrNull(3.seconds) { records.await() }
        records.cancel()
        answered
    }

    /** With the watchdog: a night is over some time after its last window. */
    suspend fun processHrv() = hrv.process()

    private suspend fun hrvSchedule(a: JSONObject): JSONObject {
        if (a.has("mode")) {
            val new = HrvSchedule(
                a.getString("mode"), a.getInt("startMinute"), a.getInt("endMinute"),
                a.getInt("windowMinutes"), a.getInt("periodMinutes"), a.getInt("minBattery"),
            )
            setHrvPref(HrvSchedule.ID, new.hex())
        }
        val stored = koin.get<WatchPrefRealDao>().getAllFlow().first().firstOrNull { it.id == HrvSchedule.ID }?.value
        val s = stored?.removePrefix(RAW_PREF_PREFIX)?.let(HrvSchedule::parse) ?: return JSONObject().put("mode", "off")
        return JSONObject().put("mode", s.mode).put("startMinute", s.start).put("endMinute", s.end)
            .put("windowMinutes", s.window).put("periodMinutes", s.period).put("minBattery", s.minBattery)
    }

    private suspend fun hrvMeasure(minutes: Int, raw: Boolean): JSONObject {
        require(!raw || minutes <= 10) { "samples are recorded for at most 10 minutes" }
        // The watch ignores a request that comes late, so it has to be there now
        connected()
        val now = System.currentTimeMillis() / 1000
        setHrvPref(if (raw) HrvRequest.RAW_ID else HrvRequest.ID, HrvRequest.hex(now, minutes))
        return JSONObject().put("requested", now).put("minutes", minutes)
    }

    private suspend fun setHrvPref(id: String, hex: String) {
        val r = setSettings(JSONObject().put(id, RAW_PREF_PREFIX + hex))
        check(r.getBoolean("onWatch")) { "the watch did not take it: not connected, or a firmware without the interval log" }
    }

    private suspend fun hrvShow(a: JSONObject): JSONObject {
        val now = System.currentTimeMillis() / 1000
        val start = a.optLong("start", now - TimeUnit.DAYS.toSeconds(1))
        val end = a.optLong("end", now)
        // The watch sends what it has with its health data
        libPebble.watches.value.filterIsInstance<ConnectedPebbleDevice>().firstOrNull()?.let { syncHealth(it, false) }
        val sleep = libPebble.getSleepEntries(start - TimeUnit.DAYS.toSeconds(1), end)
        return hrv.show(start, end) { from, to -> sleep.any { it.startTime < to && it.startTime + it.duration > from } }
    }

    private suspend fun hrvExport(a: JSONObject): JSONObject {
        val now = System.currentTimeMillis() / 1000
        val file = link.tempFile()
        try {
            val raw = a.optBoolean("raw")
            val start = a.optLong("start", 0)
            val end = a.optLong("end", now)
            val count = if (raw) hrv.exportRaw(start, end, file) else hrv.export(start, end, file)
            return JSONObject().put("blob", link.upload(file, "hrv.jsonl")).put(if (raw) "samples" else "beats", count)
        } finally {
            file.delete()
        }
    }

    /** Export into Health Connect, where other apps on the phone read it. Its permissions come from adb or a tap. */
    private suspend fun healthConnect(a: JSONObject): JSONObject {
        val sync: PlatformHealthSync = KoinPlatform.getKoin().get()
        val tracker: HealthSyncTracker = KoinPlatform.getKoin().get()
        if (a.has("enabled")) {
            check(!a.getBoolean("enabled") || sync.hasPermission()) { "no permission to write to Health Connect" }
            tracker.setEnabled(a.getBoolean("enabled"))
            sync.sync()
        }
        if (a.optBoolean("resend")) {
            check(tracker.enabled.value) { "the export is off" }
            // The export skips what is older than its last write, so late data needs this. Same records
            // replace each other in Health Connect.
            tracker.lastSyncedStepsTimestamp = 0
            tracker.lastSyncedOverlayTimestamp = 0
            extra.forgetExported()
            sync.sync()
            hrv.resend()
        }
        return JSONObject().put("available", sync.isAvailable()).put("permission", sync.hasPermission())
            .put("enabled", tracker.enabled.value)
            .put("writtenUntil", tracker.lastSyncedStepsTimestamp).put("sessionsUntil", tracker.lastSyncedOverlayTimestamp)
            .put("calories", JSONObject().put("permission", calories.mayWrite()).put("failure", caloriesFailure ?: JSONObject.NULL))
    }

    /** After every export: all workouts, because one can arrive late and a permission too. What is there already costs one look. */
    private suspend fun exportCalories() {
        caloriesFailure = try {
            calories.export { libPebble.getActivitySessions(0, System.currentTimeMillis() / 1000) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w("PebbleLink", "calories of workouts not exported", e)
            "$e"
        }
    }

    @Volatile private var caloriesFailure: String? = null

    private fun showPauses(pauses: List<WorkoutPause>) =
        JSONArray(pauses.map { JSONObject().put("start", it.start).put("end", it.end) })

    /** Another end, pauses or calories for a stored workout, here and in Health Connect. Changes nothing without "apply". */
    private suspend fun correctWorkout(a: JSONObject): JSONObject {
        val asked = a.getLong("start")
        val dao = koin.get<HealthDao>()
        val old = libPebble.getActivitySessions(asked - 60, asked + 61).minByOrNull { kotlin.math.abs(it.startTime - asked) }
            ?: error("no workout starts within a minute of that time")
        val end = a.optLong("end", old.startTime + old.duration)
        val oldPauses = extra.get(old.type, old.startTime)
        val pauses = a.optJSONArray("pauses")?.let { given ->
            WorkoutRules.check(
                old.startTime, end, System.currentTimeMillis() / 1000,
                List(given.length()) { given.getJSONObject(it).run { WorkoutPause(getLong("start"), getLong("end")) } },
            )
        } ?: oldPauses
        val wasEstimated = extra.estimated(old.type, old.startTime)
        val answer = JSONObject().put("kind", HealthValues.sessionKind(old.type)).put("start", old.startTime)
        var estimated = wasEstimated
        var new = old.copy(duration = end - old.startTime)
        if (a.has("activeKcal") || a.optBoolean("estimateCalories")) {
            val parts = Calories.parts(old.startTime, end, pauses)
            val body = libPebble.healthSettings.first()
            estimated = !a.has("activeKcal")
            new = if (estimated) {
                val e = Calories.estimate(body, parts, dao.getHealthDataForRange(old.startTime - 60, end))
                require(e.heartRateMinutes > 0) { "no heart rate is stored for this workout" }
                answer.put("estimatedFrom", JSONObject().put("minutes", e.minutes).put("withHeartRate", e.heartRateMinutes))
                new.copy(activeKiloCalories = e.activeKcal, restingKiloCalories = e.restingKcal)
            } else {
                val kcal = a.getInt("activeKcal")
                require(kcal in 0..20_000) { "$kcal kcal is out of range" }
                new.copy(activeKiloCalories = kcal, restingKiloCalories = Calories.resting(body, parts.sumOf { it.last + 1 - it.first }))
            }
        }
        fun show(w: OverlayDataEntity, p: List<WorkoutPause>, estimated: Boolean) =
            JSONObject().put("end", w.startTime + w.duration).put("seconds", w.duration).put("pauses", showPauses(p))
                .put("activeKiloCalories", w.activeKiloCalories).put("restingKiloCalories", w.restingKiloCalories).put("caloriesEstimated", estimated)
        answer.put("before", show(old, oldPauses, wasEstimated)).put("after", show(new, pauses, estimated))
        if (!a.optBoolean("apply")) return answer.put("applied", false)

        extra.put(old.type, old.startTime, new.duration, pauses)
        extra.setEstimated(old.type, old.startTime, estimated)
        dao.insertOverlayData(listOf(new))
        val exported = KoinPlatform.getKoin().get<HealthSyncTracker>().enabled.value
        if (exported) {
            // The export's records have no id of ours: another end would be a second workout
            val start = java.time.Instant.ofEpochSecond(old.startTime)
            HealthConnectClient.getOrCreate(ctx)
                .deleteRecords(ExerciseSessionRecord::class, TimeRangeFilter.between(start, start.plusSeconds(1)))
            val sync = KoinPlatform.getKoin().get<PlatformHealthSync>()
            try {
                sync.writeExercise(new)
            } catch (e: Exception) {
                error("changed here, but Health Connect has no record of this workout now: repeat the command ($e)")
            }
            val failure = calories.export { listOf(new) }
            check(!calories.missing() || calories.upToDate(new)) { "changed here, but not the calories in Health Connect: no permission to write them" }
            check(calories.upToDate(new)) { "changed here, but not the calories in Health Connect: repeat the command ($failure)" }
        }
        return answer.put("applied", true).put("healthConnect", exported)
    }

    private suspend fun screenshot(): JSONObject {
        val image = awaitConnected(20).takeScreenshot() ?: error("the watch sent no screenshot")
        val file = link.tempFile()
        try {
            file.outputStream().use { image.asAndroidBitmap().compress(Bitmap.CompressFormat.PNG, 100, it) }
            return JSONObject().put("blob", link.upload(file, "screenshot.png")).put("width", image.width).put("height", image.height)
        } finally {
            file.delete()
        }
    }

    private suspend fun logs(): JSONObject {
        val w = libPebble.watches.value.filterIsInstance<CommonConnectedDevice>().firstOrNull() ?: connected()
        return uploadAndDelete(w.gatherLogs() ?: error("the watch sent no logs"), "watch.log")
    }

    private suspend fun coreDump(unread: Boolean): JSONObject {
        val w = libPebble.watches.value.filterIsInstance<CommonConnectedDevice>().firstOrNull() ?: connected()
        return uploadAndDelete(w.getCoreDump(unread) ?: error("the watch has no core dump"), "coredump.bin")
    }

    private fun uploadAndDelete(path: Path, name: String): JSONObject {
        val file = File(path.toString())
        try {
            return JSONObject().put("blob", link.upload(file, name))
        } finally {
            file.delete()
        }
    }

    // --- firmware

    private fun firmwareState(s: FirmwareUpdateStatus): String = when (s) {
        is FirmwareUpdateStatus.NotInProgress.Idle -> s.lastFailure?.let { "failed: ${it.message}" } ?: "idle"
        is FirmwareUpdateStatus.NotInProgress.ErrorStarting -> "failed: ${s.error}"
        is FirmwareUpdateStatus.WaitingToStart -> "starting"
        is FirmwareUpdateStatus.InProgress -> "${(s.progress.value * 100).toInt()} %"
        is FirmwareUpdateStatus.WaitingForReboot -> "rebooting"
    }

    private suspend fun flash(a: JSONObject, progress: (String) -> Unit): JSONObject {
        val watch = libPebble.watches.value.filterIsInstance<CommonConnectedDevice>().firstOrNull() ?: awaitConnected(20)
        val before = watch.watchInfo
        val file = link.download(a.getJSONObject("blob"), MAX_PBZ)
        val manifest = try {
            val all = PbzFirmware(Path(file.path)).manifests.map { it.manifest.firmware }
            FlashRules.check(
                files = all.map { FlashRules.File(it.type, it.hwRev.revision, it.versionTag) },
                board = before.platform.revision,
                recovery = before.recoveryFwVersion?.stringVersion,
                inRecovery = before.runningFwVersion.isRecovery,
                battery = watch.batteryLevel,
            )
            val states = koin.get<LastFirmwareUpdateStates>()
            states.clear(watch.identifier)
            // libpebble3 picks the slot, or goes through recovery when the bootloader would keep the old build.
            watch.sideloadFirmware(Path(file.path), FirmwareUpdateTrigger.Sideload)
            follow(states, watch.identifier, progress)
            all.first()
        } finally {
            file.delete()
        }
        progress("waiting for the watch to start the new firmware")
        // The old connection may still look alive for a moment: wait for it to go first.
        withTimeoutOrNull(60.seconds) { libPebble.watches.first { l -> l.none { it is CommonConnectedDevice } } }
        val after = withTimeoutOrNull(5.minutes) {
            libPebble.watches.first { l -> l.any { it is CommonConnectedDevice } }.filterIsInstance<CommonConnectedDevice>().first()
        } ?: error("written, but the watch did not reconnect within 5 minutes")
        val now = after.watchInfo.runningFwVersion
        check(!now.isRecovery) { "the watch came back in its recovery firmware" }
        check(now.stringVersion.removePrefix("v") == manifest.versionTag?.removePrefix("v")) {
            "the watch runs ${now.stringVersion}, not ${manifest.versionTag}"
        }
        return JSONObject()
            .put("from", before.runningFwVersion.stringVersion).put("fromBuild", before.runningFwVersion.timestamp.epochSeconds)
            .put("running", now.stringVersion).put("runningBuild", now.timestamp.epochSeconds)
            .put("fileBuild", manifest.timestamp)
    }

    private suspend fun follow(states: LastFirmwareUpdateStates, id: PebbleIdentifier, progress: (String) -> Unit) {
        var shown = -1
        // libpebble3 loses the outcome when the connection goes: a watch that is gone during the transfer means it failed.
        val gone = libPebble.watches.map { l -> l.none { it.identifier == id && it is CommonConnectedDevice } }.distinctUntilChanged()
        val end = withTimeoutOrNull(40.minutes) {
            combine(states.state(id), gone) { s, away -> s to away }.transformLatest { (s, away) ->
                if (away && s is FirmwareUpdateStatus.InProgress) {
                    delay(3.seconds)
                    error("the watch disconnected at $shown %; its running firmware is unchanged, flash again once it is back")
                }
                if (s is FirmwareUpdateStatus.InProgress) {
                    s.progress.collect {
                        val percent = (it * 20).toInt() * 5
                        if (percent > shown) {
                            shown = percent
                            progress("$percent %")
                        }
                    }
                } else {
                    if (s is FirmwareUpdateStatus.WaitingForReboot && s.viaPrf) progress("going through the recovery firmware")
                    emit(s)
                }
            }.first { it is FirmwareUpdateStatus.NotInProgress || it is FirmwareUpdateStatus.WaitingForReboot && !it.viaPrf }
        } ?: error("flashing did not finish within 40 minutes")
        if (end is FirmwareUpdateStatus.NotInProgress) error("not flashed: ${firmwareState(end)}")
    }

    // --- notifications

    private suspend fun notify(a: JSONObject): JSONObject {
        val item = buildTimelineNotification(parentId = SystemAppIDs.ANDROID_NOTIFICATIONS_UUID, timestamp = Clock.System.now()) {
            attributes {
                title { a.getString("title") }
                a.optString("body").takeIf { it.isNotEmpty() }?.let { body { it } }
                tinyIcon { TimelineIcon.NotificationGeneric }
            }
        }
        libPebble.sendNotification(item)
        return JSONObject().put("id", item.itemId.toString())
    }

    private suspend fun notifications(limit: Int) = JSONArray(
        libPebble.mostRecentNotificationsFor(null, null, null, limit).first().map {
            JSONObject().put("time", it.timestamp.instant.epochSeconds).put("app", it.pkg).put("title", it.title ?: "")
                .put("body", it.body ?: "").put("decision", it.decision.name)
        },
    )

    private suspend fun notificationApps(a: JSONObject): Any {
        if (a.has("package")) {
            val mute = MuteState.entries.firstOrNull { it.name.equals(a.getString("mute"), true) }
                ?: error("mute: one of ${MuteState.entries.joinToString { it.name.lowercase() }}")
            libPebble.updateNotificationAppMuteState(a.getString("package"), mute)
            return JSONObject().put("package", a.getString("package")).put("mute", mute.name.lowercase())
        }
        return JSONArray(
            libPebble.notificationApps().first().map {
                JSONObject().put("package", it.app.packageName).put("name", it.app.name)
                    .put("mute", it.app.muteState.name.lowercase()).put("count", it.count)
            },
        )
    }

    // --- everything else the watch understands

    /** Sends raw Pebble Protocol frames and returns what the watch answers on those endpoints. */
    private suspend fun protocol(a: JSONObject): JSONObject {
        val frames = a.getJSONArray("send").let { l -> (0 until l.length()).map { RawProtocol.parse(l.getString(it)) } }
        val endpoints = frames.map { RawProtocol.endpoint(it) }.toSet()
        val watch = awaitConnected(20)
        val replies = JSONArray()
        withTimeoutOrNull(a.optInt("seconds", 3).coerceIn(0, 120).seconds) {
            // Undispatched: listening before the first frame goes out.
            launch(start = CoroutineStart.UNDISPATCHED) {
                watch.rawInboundMessages.collect {
                    if (RawProtocol.endpoint(it) in endpoints) replies.put(it.joinToString("") { b -> "%02x".format(b) })
                }
            }
            frames.forEach { watch.sendPPMessage(it) }
            delay(Long.MAX_VALUE)
        }
        return JSONObject().put("replies", replies)
    }

    private suspend fun update(a: JSONObject, progress: (String) -> Unit): JSONObject {
        val file = link.download(a.getJSONObject("blob"), MAX_APK)
        try {
            progress("installing")
            return JSONObject().put("outcome", SelfUpdate.install(ctx, file))
        } finally {
            file.delete()
        }
    }
}
