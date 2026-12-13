package com.gpsnetmonitor.gps_net_monitor

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.GnssStatus
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import androidx.core.content.ContextCompat
import java.util.concurrent.CopyOnWriteArraySet
import kotlin.math.roundToInt

class GpsForegroundService : Service() {

    companion object {
        const val ACTION_START = "com.gpsnetmonitor.gps.START"
        const val ACTION_STOP = "com.gpsnetmonitor.gps.STOP"

        private const val CHANNEL_ID = "native_gps_tracking"
        private const val NOTIFICATION_ID = 7002

        private val lock = Any()
        private val listeners =
            CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()

        private var latestSnapshot: Map<String, Any?> = mapOf(
            "gpsStatus" to "รอเริ่มติดตาม",
            "gpsSourceStatus" to "ยังไม่เริ่มบริการ",
            "gpsAcceptedStatus" to "ยังไม่มีพิกัดผ่านตัวกรอง",
            "provider" to "GPS_PROVIDER",
            "gpsRawFixCount" to 0,
            "gpsAcceptedFixCount" to 0,
            "gpsRejectedFixCount" to 0
        )

        fun start(context: Context) {
            val intent = Intent(context, GpsForegroundService::class.java)
                .setAction(ACTION_START)
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            val intent = Intent(context, GpsForegroundService::class.java)
                .setAction(ACTION_STOP)
            context.startService(intent)
        }

        fun isRunning(): Boolean = running

        @Volatile
        private var running = false

        fun snapshot(): Map<String, Any?> =
            synchronized(lock) { HashMap(latestSnapshot) }

        fun addListener(listener: (Map<String, Any?>) -> Unit) {
            listeners.add(listener)
            listener(snapshot())
        }

        fun removeListener(listener: (Map<String, Any?>) -> Unit) {
            listeners.remove(listener)
        }

        private fun publish(data: Map<String, Any?>) {
            synchronized(lock) {
                latestSnapshot = HashMap(data)
            }
            val copy = snapshot()
            listeners.forEach { listener ->
                try {
                    listener(copy)
                } catch (_: Exception) {
                }
            }
        }
    }

    private lateinit var locationManager: LocationManager
    private val handler = Handler(Looper.getMainLooper())
    private val filter = GpsAdaptiveFilter()

    private var locationListener: LocationListener? = null
    private var gpsUpdatesRegistered = false
    private var gnssCallback: GnssStatus.Callback? = null

    private var rawCount = 0
    private var acceptedCount = 0
    private var rejectedCount = 0

    private var startedElapsed = 0L
    private var firstFixElapsed = 0L
    private var lastRawElapsed = 0L
    private var lastAcceptedElapsed = 0L
    private var lastRawMeasurementElapsedNanos = 0L
    private var lastAcceptedMeasurementElapsedNanos = 0L
    private var lastRecoveryElapsed = 0L
    private var lastNotificationElapsed = 0L

    private var rawAccuracy: Float? = null
    private var rawFixTimestampMillis: Long? = null
    private var lastRejectReason = "ยังไม่มีข้อมูล"
    private var acquisitionSeconds = 0.0

    private var visibleSatellites: Int? = null
    private var usedSatellites: Int? = null
    private var cn0Mean: Double? = null
    private var cn0Max: Double? = null
    private var strongSatellites: Int? = null
    private var lastSatelliteStatusElapsed = 0L

    private var lastAcceptedLocation: Location? = null
    private var isStationary = false

    private val watchdog = object : Runnable {
        override fun run() {
            if (!running) return

            val now = SystemClock.elapsedRealtime()
            val rawAge = if (lastRawElapsed > 0L) {
                (now - lastRawElapsed) / 1000.0
            } else {
                (now - startedElapsed) / 1000.0
            }

            val providerEnabled = try {
                locationManager.isProviderEnabled(LocationManager.GPS_PROVIDER)
            } catch (_: Exception) {
                false
            }

            if (!providerEnabled) {
                updateStatus("GPS ปิดอยู่ กรุณาเปิดบริการตำแหน่ง")
            } else {
                if (!gpsUpdatesRegistered) requestGpsUpdates()

                if (lastRawElapsed == 0L) {
                    acquisitionSeconds = rawAge
                    if (rawAge > 60.0) {
                        updateStatus("ยังไม่ได้รับ Fix แรก กำลังฟื้นฟู GPS")
                        recoverGps(now)
                    } else {
                        updateStatus("กำลังค้นหาดาวเทียม")
                    }
                } else if (rawAge > 60.0) {
                    updateStatus("GPS ขาดช่วง กำลังฟื้นฟู")
                    recoverGps(now)
                } else if (rawAge > 10.0) {
                    updateStatus("รอสัญญาณ GPS")
                }
            }

            handler.postDelayed(this, 5000L)
        }
    }

    private val freshnessTicker = object : Runnable {
        override fun run() {
            if (!running) return
            publishSnapshot()
            handler.postDelayed(this, 1000L)
        }
    }

    override fun onCreate() {
        super.onCreate()
        locationManager =
            getSystemService(Context.LOCATION_SERVICE) as LocationManager
        createNotificationChannel()
    }

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int
    ): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopTracking()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START, null -> {
                startForegroundNow()
                startTracking()
            }
        }
        return START_STICKY
    }

    private fun startForegroundNow() {
        val stopIntent = Intent(this, GpsForegroundService::class.java)
            .setAction(ACTION_STOP)

        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }

        val stopPendingIntent = PendingIntent.getService(
            this, 7002, stopIntent, pendingFlags
        )

        val notification = buildNotification(
            "กำลังเริ่มอ่าน GPS…",
            stopPendingIntent
        )

        startForeground(NOTIFICATION_ID, notification)
    }

    private fun buildNotification(
        message: String,
        stopPendingIntent: PendingIntent
    ): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        return builder
            .setContentTitle("GPS Net Monitor")
            .setContentText(message)
            .setSmallIcon(android.R.drawable.ic_menu_mylocation)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .addAction(
                android.R.drawable.ic_media_pause,
                "หยุด",
                stopPendingIntent
            )
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Native GPS Tracking",
                NotificationManager.IMPORTANCE_LOW
            )
            channel.description = "บริการติดตาม GPS และ GNSS"
            val manager =
                getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }

    private fun startTracking() {
        if (running) return

        val fineGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        if (!fineGranted) {
            updateStatus("ไม่ได้รับอนุญาตตำแหน่งแบบละเอียด")
            stopSelf()
            return
        }

        running = true
        startedElapsed = SystemClock.elapsedRealtime()
        firstFixElapsed = 0L
        lastRawElapsed = 0L
        lastAcceptedElapsed = 0L
        lastRawMeasurementElapsedNanos = 0L
        lastAcceptedMeasurementElapsedNanos = 0L
        lastRecoveryElapsed = 0L

        filter.reset()
        lastAcceptedLocation = null
        rawCount = 0
        acceptedCount = 0
        rejectedCount = 0
        rawAccuracy = null
        rawFixTimestampMillis = null
        lastRejectReason = "ยังไม่มีข้อมูล"
        acquisitionSeconds = 0.0
        visibleSatellites = null
        usedSatellites = null
        cn0Mean = null
        cn0Max = null
        strongSatellites = null
        lastSatelliteStatusElapsed = 0L
        isStationary = false
        lastNotificationElapsed = 0L

        publish(
            mapOf(
                "gpsStatus" to "กำลังค้นหาดาวเทียม",
                "gpsSourceStatus" to "Native GPS กำลังทำงาน",
                "gpsAcceptedStatus" to "รอพิกัดแรก",
                "provider" to LocationManager.GPS_PROVIDER,
                "gpsRawFixCount" to 0,
                "gpsAcceptedFixCount" to 0,
                "gpsRejectedFixCount" to 0,
                "gpsAcquisitionSeconds" to 0.0,
                "gpsTimeToFirstFixSeconds" to null,
                "gpsRawAccuracy" to null,
                "gpsRawFixTimestamp" to null,
                "gpsRawAgeSeconds" to null,
                "gpsRawFresh" to false,
                "gpsPositionAgeSeconds" to null,
                "gpsPositionFresh" to false,
                "gpsLastRejectReason" to lastRejectReason,
                "satellites" to null,
                "satellitesUsed" to null,
                "cn0MeanDbHz" to null,
                "cn0MaxDbHz" to null,
                "satellitesStrong" to null,
                "satelliteStatusAgeSeconds" to null,
                "satelliteStatusFresh" to false,
                "latitude" to null,
                "longitude" to null,
                "accuracy" to null,
                "speedKmh" to null,
                "fixTimestamp" to null,
                "gpsFresh" to false
            )
        )

        registerGnssCallback()
        requestGpsUpdates()
        handler.removeCallbacks(freshnessTicker)
        handler.postDelayed(freshnessTicker, 1000L)
        handler.removeCallbacks(watchdog)
        handler.postDelayed(watchdog, 5000L)
    }

    private fun requestGpsUpdates() {
        if (!running || gpsUpdatesRegistered) return

        val fineGranted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        if (!fineGranted) {
            updateStatus("ไม่ได้รับอนุญาตตำแหน่งแบบละเอียด")
            return
        }

        try {
            if (!locationManager.isProviderEnabled(LocationManager.GPS_PROVIDER)) {
                updateStatus("GPS ปิดอยู่ กรุณาเปิดบริการตำแหน่ง")
                return
            }

            if (locationListener == null) {
                locationListener = object : LocationListener {
                    override fun onLocationChanged(location: Location) {
                        processLocation(location)
                    }

                    @Deprecated("Deprecated by Android")
                    override fun onStatusChanged(
                        provider: String?,
                        status: Int,
                        extras: android.os.Bundle?
                    ) {
                    }

                    override fun onProviderEnabled(provider: String) {
                        if (provider == LocationManager.GPS_PROVIDER) {
                            requestGpsUpdates()
                        }
                    }

                    override fun onProviderDisabled(provider: String) {
                        if (provider == LocationManager.GPS_PROVIDER) {
                            gpsUpdatesRegistered = false
                            filter.reset()
                            lastAcceptedLocation = null
                            lastAcceptedElapsed = 0L
                            lastRawElapsed = 0L
                            lastRawMeasurementElapsedNanos = 0L
                            lastAcceptedMeasurementElapsedNanos = 0L
                            startedElapsed = SystemClock.elapsedRealtime()
                            firstFixElapsed = 0L
                            lastRecoveryElapsed = 0L
                            acquisitionSeconds = 0.0
                            rawAccuracy = null
                            rawFixTimestampMillis = null
                            isStationary = false
                            lastRejectReason = "provider_disabled"
                            visibleSatellites = null
                            usedSatellites = null
                            cn0Mean = null
                            cn0Max = null
                            strongSatellites = null
                            lastSatelliteStatusElapsed = 0L
                            val data = HashMap(snapshot())
                            data["gpsStatus"] = "GPS ปิดอยู่"
                            data["gpsAcceptedStatus"] = "GPS Provider ปิดอยู่"
                            data["gpsAcquisitionSeconds"] = 0.0
                            data["gpsTimeToFirstFixSeconds"] = null
                            data["gpsRawAccuracy"] = null
                            data["gpsRawFixTimestamp"] = null
                            data["gpsRawAgeSeconds"] = null
                            data["gpsRawFresh"] = false
                            data["gpsPositionAgeSeconds"] = null
                            data["gpsPositionFresh"] = false
                            data["gpsLastRejectReason"] = lastRejectReason
                            data["satellites"] = null
                            data["satellitesUsed"] = null
                            data["cn0MeanDbHz"] = null
                            data["cn0MaxDbHz"] = null
                            data["satellitesStrong"] = null
                            applySatelliteFreshness(data, SystemClock.elapsedRealtime())
                            data["latitude"] = null
                            data["longitude"] = null
                            data["accuracy"] = null
                            data["speedKmh"] = null
                            data["fixTimestamp"] = null
                            data["gpsFresh"] = false
                            publish(data)
                            updateNotificationIfNeeded()
                        }
                    }
                }
            }

            val listener = locationListener ?: return
            locationManager.removeUpdates(listener)
            locationManager.requestLocationUpdates(
                LocationManager.GPS_PROVIDER,
                1000L,
                0f,
                listener,
                Looper.getMainLooper()
            )
            gpsUpdatesRegistered = true
            updateStatus("กำลังรับข้อมูล GPS จริง")
        } catch (e: SecurityException) {
            gpsUpdatesRegistered = false
            updateStatus("ไม่มีสิทธิ์อ่าน GPS")
        } catch (e: Exception) {
            gpsUpdatesRegistered = false
            updateStatus("เริ่ม GPS ไม่สำเร็จ: ${e.javaClass.simpleName}")
        }
    }

    private fun processLocation(location: Location) {
        if (!running) return

        val now = SystemClock.elapsedRealtime()
        rawCount++

        val isMock = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            location.isMock
        } else {
            @Suppress("DEPRECATION")
            location.isFromMockProvider
        }

        if (isMock) {
            rejectedCount++
            lastRejectReason = "mock_location"
            publishSnapshot()
            return
        }

        // Validate the real GNSS measurement clock.
        val measurementElapsedNanos = location.elapsedRealtimeNanos
        val measurementNowNanos = SystemClock.elapsedRealtimeNanos()

        if (measurementElapsedNanos <= 0L ||
            measurementElapsedNanos > measurementNowNanos ||
            (lastRawMeasurementElapsedNanos > 0L &&
                measurementElapsedNanos <= lastRawMeasurementElapsedNanos)
        ) {
            rejectedCount++
            lastRejectReason = "invalid_gnss_measurement_time"
            publishSnapshot()
            return
        }

        // Keep callback time for the existing recovery watchdog.
        lastRawElapsed = now
        lastRawMeasurementElapsedNanos = measurementElapsedNanos
        rawFixTimestampMillis = location.time
        rawAccuracy = if (location.hasAccuracy()) location.accuracy else null
        if (firstFixElapsed == 0L) firstFixElapsed = now

        val speed = if (location.hasSpeed() && location.speed.isFinite() &&
            location.speed >= 0f
        ) location.speed.toDouble() else null
        val speedAccuracy = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            location.hasSpeedAccuracy() && location.speedAccuracyMetersPerSecond.isFinite()
        ) location.speedAccuracyMetersPerSecond.toDouble() else null

        val decision = filter.evaluate(
            GpsAdaptiveFilter.GpsFix(
                latitude = location.latitude,
                longitude = location.longitude,
                accuracyMeters = location.accuracy.toDouble(),
                elapsedRealtimeNanos = location.elapsedRealtimeNanos,
                speedMetersPerSecond = speed,
                speedAccuracyMetersPerSecond = speedAccuracy
            )
        )
        isStationary = decision.stationary

        if (!decision.accepted) {
            rejectedCount++
            lastRejectReason = decision.reason
            publishSnapshot()
            return
        }

        acceptedCount++
        lastAcceptedLocation = Location(location)
        lastAcceptedElapsed = now
        lastAcceptedMeasurementElapsedNanos = measurementElapsedNanos

        lastRejectReason = "ไม่มี"
        publishSnapshot()
        updateNotificationIfNeeded()
    }

    private fun registerGnssCallback() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        if (gnssCallback != null) return

        try {
            val callback = object : GnssStatus.Callback() {
                override fun onSatelliteStatusChanged(status: GnssStatus) {
                    val total = status.satelliteCount
                    var used = 0
                    var sum = 0.0
                    var maxValue = 0.0
                    var count = 0
                    var strong = 0

                    for (i in 0 until total) {
                        val cn0 = status.getCn0DbHz(i).toDouble()
                        if (status.usedInFix(i)) used++
                        if (cn0.isFinite() && cn0 > 0.0) {
                            sum += cn0
                            count++
                            if (cn0 > maxValue) maxValue = cn0
                            if (cn0 >= 25.0) strong++
                        }
                    }

                    visibleSatellites = total
                    usedSatellites = used
                    cn0Mean = if (count > 0) sum / count else null
                    cn0Max = if (count > 0) maxValue else null
                    strongSatellites = strong
                    lastSatelliteStatusElapsed = SystemClock.elapsedRealtime()
                    publishSnapshot()
                }
            }

            val registered = locationManager.registerGnssStatusCallback(
                callback,
                handler
            )
            gnssCallback = if (registered) callback else null
        } catch (_: Exception) {
            gnssCallback = null
        }
    }

    private fun recoverGps(now: Long) {
        if (lastRecoveryElapsed > 0L &&
            now - lastRecoveryElapsed < 120_000L
        ) return

        lastRecoveryElapsed = now
        try {
            locationListener?.let {
                locationManager.removeUpdates(it)
            }
            gpsUpdatesRegistered = false
            requestGpsUpdates()
        } catch (_: Exception) {
        }
    }

    private fun applySatelliteFreshness(
        data: MutableMap<String, Any?>,
        nowElapsed: Long
    ) {
        val ageSeconds = if (lastSatelliteStatusElapsed > 0L) {
            (nowElapsed - lastSatelliteStatusElapsed) / 1000.0
        } else null
        val fresh = ageSeconds != null && ageSeconds <= 10.0
        data["satelliteStatusAgeSeconds"] = ageSeconds
        data["satelliteStatusFresh"] = fresh
        data["satellites"] = if (fresh) visibleSatellites else null
        data["satellitesUsed"] = if (fresh) usedSatellites else null
        data["cn0MeanDbHz"] = if (fresh) cn0Mean else null
        data["cn0MaxDbHz"] = if (fresh) cn0Max else null
        data["satellitesStrong"] = if (fresh) strongSatellites else null
    }

    private fun updateStatus(status: String) {
        val data = HashMap(snapshot())
        data["gpsStatus"] = status
        data["gpsSourceStatus"] =
            if (running) "Native GPS กำลังทำงาน" else "หยุดบริการ"
        val now = SystemClock.elapsedRealtime()
        val nowNanos = SystemClock.elapsedRealtimeNanos()
        val rawAge = if (
            lastRawMeasurementElapsedNanos > 0L &&
            nowNanos >= lastRawMeasurementElapsedNanos
        ) {
            (nowNanos - lastRawMeasurementElapsedNanos) / 1_000_000_000.0
        } else null
        val positionAge = if (
            lastAcceptedMeasurementElapsedNanos > 0L &&
            nowNanos >= lastAcceptedMeasurementElapsedNanos
        ) {
            (nowNanos - lastAcceptedMeasurementElapsedNanos) / 1_000_000_000.0
        } else null
        val rawFresh = running && rawAge != null && rawAge <= 3.0
        val positionFresh = running && positionAge != null && positionAge <= 3.0
        data["gpsAcquisitionSeconds"] = acquisitionSeconds
        data["gpsRawFixTimestamp"] = rawFixTimestampMillis
        data["gpsRawAgeSeconds"] = rawAge
        data["gpsRawFresh"] = rawFresh
        data["gpsPositionAgeSeconds"] = positionAge
        data["gpsPositionFresh"] = positionFresh
        data["ageSeconds"] = rawAge
        data["gpsFresh"] = rawFresh
        applySatelliteFreshness(data, now)
        publish(data)
        updateNotificationIfNeeded()
    }

    private fun publishSnapshot() {
        val data = HashMap(snapshot())
        val location = lastAcceptedLocation
        val nowElapsed = SystemClock.elapsedRealtime()
        val nowElapsedNanos = SystemClock.elapsedRealtimeNanos()
        val acceptedAge = if (
            lastAcceptedMeasurementElapsedNanos > 0L &&
            nowElapsedNanos >= lastAcceptedMeasurementElapsedNanos
        ) {
            (nowElapsedNanos - lastAcceptedMeasurementElapsedNanos) /
                1_000_000_000.0
        } else null
        val rawAge = if (
            lastRawMeasurementElapsedNanos > 0L &&
            nowElapsedNanos >= lastRawMeasurementElapsedNanos
        ) {
            (nowElapsedNanos - lastRawMeasurementElapsedNanos) /
                1_000_000_000.0
        } else null
        val rawFresh = running && rawAge != null && rawAge in 0.0..3.0
        val acceptedFresh = running && location != null &&
            acceptedAge != null && acceptedAge in 0.0..3.0

        data["gpsStatus"] = when {
            rawAge == null || rawAge > 10.0 -> "สัญญาณ GNSS ขาดช่วง / กำลังค้นหา"
            location == null -> "รับ GNSS ดิบแล้ว · รอพิกัดผ่านตัวกรอง"
            !acceptedFresh && isStationary -> "GNSS สด · คงพิกัด Anchor ขณะจอดนิ่ง"
            !acceptedFresh -> "GNSS สด · รอพิกัดใหม่ผ่านตัวกรอง"
            isStationary -> "GPS จับตำแหน่งขณะจอดนิ่ง"
            else -> "GPS กำลังติดตาม"
        }

        data["gpsRawFixTimestamp"] = rawFixTimestampMillis
        data["gpsRawAgeSeconds"] = rawAge
        data["gpsRawFresh"] = rawFresh
        data["gpsPositionAgeSeconds"] = acceptedAge
        data["gpsPositionFresh"] = acceptedFresh
        data["ageSeconds"] = rawAge
        data["gpsFresh"] = rawFresh
        applySatelliteFreshness(data, nowElapsed)

        data["gpsSourceStatus"] = "Native GPS_PROVIDER"
        data["gpsAcceptedStatus"] = if (location != null) {
            "มีพิกัดผ่านตัวกรอง"
        } else {
            "ยังไม่มีพิกัดผ่านตัวกรอง"
        }

        data["provider"] = LocationManager.GPS_PROVIDER
        data["gpsRawFixCount"] = rawCount
        data["gpsAcceptedFixCount"] = acceptedCount
        data["gpsRejectedFixCount"] = rejectedCount
        data["gpsRawAccuracy"] = rawAccuracy
        data["gpsLastRejectReason"] = lastRejectReason
        data["gpsAcquisitionSeconds"] =
            if (firstFixElapsed == 0L) {
                (SystemClock.elapsedRealtime() - startedElapsed) / 1000.0
            } else {
                null
            }
        data["gpsTimeToFirstFixSeconds"] =
            if (firstFixElapsed > 0L) {
                (firstFixElapsed - startedElapsed) / 1000.0
            } else {
                null
            }
        if (location != null) {
            data["latitude"] = location.latitude
            data["longitude"] = location.longitude
            data["accuracy"] = location.accuracy
            val speedAccuracy = if (
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                location.hasSpeedAccuracy() &&
                location.speedAccuracyMetersPerSecond.isFinite()
            ) location.speedAccuracyMetersPerSecond else null
            val trustedDisplaySpeed = location.hasSpeed() &&
                location.speed.isFinite() && location.speed >= 0f &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    (speedAccuracy != null && speedAccuracy in 0f..0.75f))
            data["speedKmh"] = when {
                isStationary -> 0.0
                trustedDisplaySpeed -> location.speed * 3.6
                else -> null
            }
            data["fixTimestamp"] = location.time
        }

        publish(data)
    }

    private fun updateNotificationIfNeeded() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastNotificationElapsed < 3000L) return
        lastNotificationElapsed = now

        try {
            val stopIntent = Intent(this, GpsForegroundService::class.java)
                .setAction(ACTION_STOP)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    PendingIntent.FLAG_IMMUTABLE
                } else {
                    0
                }
            val pending = PendingIntent.getService(this, 7002, stopIntent, flags)

            val text = lastAcceptedLocation?.let {
                "GPS ±${it.accuracy.roundToInt()} ม. • ผ่าน $acceptedCount จุด"
            } ?: "กำลังค้นหาดาวเทียม GPS"

            val manager =
                getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.notify(
                NOTIFICATION_ID,
                buildNotification(text, pending)
            )
        } catch (_: Exception) {
        }
    }

    private fun stopTracking() {
        running = false
        gpsUpdatesRegistered = false

        handler.removeCallbacks(freshnessTicker)
        handler.removeCallbacks(watchdog)

        try {
            locationListener?.let { locationManager.removeUpdates(it) }
        } catch (_: Exception) {
        }

        try {
            gnssCallback?.let { locationManager.unregisterGnssStatusCallback(it) }
        } catch (_: Exception) {
        }

        locationListener = null
        gnssCallback = null
        filter.reset()
        lastAcceptedLocation = null
        lastAcceptedElapsed = 0L
        firstFixElapsed = 0L
        lastRawElapsed = 0L
        lastRawMeasurementElapsedNanos = 0L
        lastAcceptedMeasurementElapsedNanos = 0L
        startedElapsed = 0L
        acquisitionSeconds = 0.0
        rawAccuracy = null
        rawFixTimestampMillis = null
        isStationary = false
        visibleSatellites = null
        usedSatellites = null
        cn0Mean = null
        cn0Max = null
        strongSatellites = null
        lastSatelliteStatusElapsed = 0L

        val data = HashMap(snapshot())
        data["gpsStatus"] = "หยุดติดตาม"
        data["gpsSourceStatus"] = "หยุดบริการ Native GPS"
        data["gpsAcceptedStatus"] = "หยุดติดตาม"
        data["gpsAcquisitionSeconds"] = null
        data["gpsTimeToFirstFixSeconds"] = null
        data["gpsRawAccuracy"] = null
        data["gpsRawFixTimestamp"] = null
        data["gpsRawAgeSeconds"] = null
        data["gpsRawFresh"] = false
        data["gpsPositionAgeSeconds"] = null
        data["gpsPositionFresh"] = false
        data["ageSeconds"] = null
        data["satellites"] = null
        data["satellitesUsed"] = null
        data["cn0MeanDbHz"] = null
        data["cn0MaxDbHz"] = null
        data["satellitesStrong"] = null
        data["satelliteStatusAgeSeconds"] = null
        data["satelliteStatusFresh"] = false
        data["latitude"] = null
        data["longitude"] = null
        data["accuracy"] = null
        data["speedKmh"] = null
        data["fixTimestamp"] = null
        data["gpsFresh"] = false
        publish(data)
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    override fun onDestroy() {
        stopTracking()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
