package com.gpsnetmonitor.gps_net_monitor

import kotlin.math.*

/** GNSS fix values copied from Android Location; no coordinate is synthesized. */
class GpsAdaptiveFilter {
    data class GpsFix(
        val latitude: Double,
        val longitude: Double,
        val accuracyMeters: Double,
        val elapsedRealtimeNanos: Long,
        val speedMetersPerSecond: Double? = null,
        val speedAccuracyMetersPerSecond: Double? = null
    )

    data class Decision(
        val accepted: Boolean,
        val reason: String,
        val stationary: Boolean
    )

    private var lastAccepted: GpsFix? = null
    private var pendingOutlier: GpsFix? = null
    private var lastRawFixElapsedRealtimeNanos: Long? = null
    private var awaitingReacquisition = false
    private var stationary = false
    private var stationaryEvidence = 0
    private var movingEvidence = 0

    fun reset() {
        lastAccepted = null
        pendingOutlier = null
        lastRawFixElapsedRealtimeNanos = null
        awaitingReacquisition = false
        stationary = false
        stationaryEvidence = 0
        movingEvidence = 0
    }

    fun evaluate(fix: GpsFix): Decision {
        if (!fix.latitude.isFinite() || fix.latitude !in -90.0..90.0 ||
            !fix.longitude.isFinite() || fix.longitude !in -180.0..180.0
        ) return Decision(false, "invalid_coordinates", stationary)

        val accuracy = fix.accuracyMeters
        if (!accuracy.isFinite() || accuracy <= 0.0 || accuracy > 150.0) {
            return Decision(false, "accuracy_out_of_range", stationary)
        }
        if (fix.elapsedRealtimeNanos <= 0L) {
            return Decision(false, "invalid_fix_time", stationary)
        }

        val previousRawTime = lastRawFixElapsedRealtimeNanos
        val rawElapsedNs = previousRawTime?.let {
            fix.elapsedRealtimeNanos - it
        }
        if (rawElapsedNs != null && rawElapsedNs <= 0L) {
            return Decision(false, "invalid_fix_time", stationary)
        }
        lastRawFixElapsedRealtimeNanos = fix.elapsedRealtimeNanos

        val previous = lastAccepted
        if (previous == null) {
            lastAccepted = fix
            pendingOutlier = null
            awaitingReacquisition = false
            return Decision(true, "first_fix", stationary)
        }

        val elapsedNs = rawElapsedNs
            ?: return Decision(false, "invalid_fix_time", stationary)
        val elapsedSeconds = elapsedNs / 1_000_000_000.0

        // Reacquisition is based on the gap between consecutive raw GNSS fixes,
        // not the age of the accepted anchor (which may be held while stationary).
        if (elapsedNs > 120_000_000_000L) {
            pendingOutlier = fix
            awaitingReacquisition = true
            return Decision(false, "reacquire_waiting_confirmation", stationary)
        }
        if (awaitingReacquisition) {
            val decision = confirmCandidate(
                fix,
                "reacquire_waiting_confirmation",
                "reacquired_after_gap"
            )
            if (decision.accepted) awaitingReacquisition = false
            return decision
        }

        val distance = distanceMeters(previous, fix)

        val speed = fix.speedMetersPerSecond
        val speedAccuracy = fix.speedAccuracyMetersPerSecond
        val trustedSpeed = speed != null && speed.isFinite() && speed >= 0.0 &&
            speedAccuracy != null && speedAccuracy.isFinite() &&
            speedAccuracy in 0.0..0.75

        val stationaryDriftLimit = max(4.0, accuracy * 0.35)
        if (trustedSpeed) {
            if (speed!! <= 0.8) {
                stationaryEvidence++
                movingEvidence = 0
            } else if (speed >= 1.8) {
                movingEvidence++
                stationaryEvidence = 0
            } else if (speed >= 1.0) {
                // Require several consecutive trusted samples for low-speed
                // movement; do not switch state on one noisy speed reading.
                movingEvidence++
                stationaryEvidence = 0
            }
        } else {
            // With no reliable speed estimate, use repeated small GNSS deltas
            // as weak evidence only; never infer motion from one noisy sample.
            if (distance <= max(4.0, (previous.accuracyMeters + accuracy) * 0.35)) {
                stationaryEvidence++
                movingEvidence = 0
            } else if (distance >= max(10.0, accuracy * 2.0)) {
                movingEvidence++
                stationaryEvidence = 0
            }
        }
        if (stationaryEvidence >= 2) stationary = true
        if (movingEvidence >= 3) stationary = false

        if (stationary && distance <= stationaryDriftLimit &&
            !(trustedSpeed && speed!! >= 1.8)
        ) {
            pendingOutlier = null
            return Decision(false, "stationary_drift", true)
        }

        val accuracyAllowance = max(
            12.0,
            (previous.accuracyMeters + accuracy) * 1.5
        )
        val maximumDistance = (55.0 * elapsedSeconds) + accuracyAllowance

        if (distance > maximumDistance) {
            return confirmCandidate(
                fix,
                "outlier_waiting_confirmation",
                "outlier_confirmed"
            )
        }

        lastAccepted = fix
        pendingOutlier = null
        return Decision(true, "normal_fix", stationary)
    }

    private fun confirmCandidate(
        fix: GpsFix,
        waitingReason: String,
        confirmedReason: String
    ): Decision {
        val candidate = pendingOutlier
        if (candidate != null) {
            val ageSeconds =
                (fix.elapsedRealtimeNanos - candidate.elapsedRealtimeNanos) / 1_000_000_000.0
            val candidateDistance = distanceMeters(candidate, fix)
            val confirmationRadius = max(
                20.0,
                (candidate.accuracyMeters + fix.accuracyMeters) * 2.0
            )
            if (ageSeconds in 0.0..15.0 && candidateDistance <= confirmationRadius) {
                lastAccepted = fix
                pendingOutlier = null
                stationary = false
                stationaryEvidence = 0
                movingEvidence = 0
                return Decision(true, confirmedReason, false)
            }
        }
        pendingOutlier = fix
        return Decision(false, waitingReason, stationary)
    }

    private fun distanceMeters(a: GpsFix, b: GpsFix): Double {
        val lat1 = Math.toRadians(a.latitude)
        val lat2 = Math.toRadians(b.latitude)
        val dLat = lat2 - lat1
        val dLon = Math.toRadians(b.longitude - a.longitude)
        val h = sin(dLat / 2.0).pow(2.0) +
            cos(lat1) * cos(lat2) * sin(dLon / 2.0).pow(2.0)
        return 2.0 * EARTH_RADIUS_METERS * asin(sqrt(h.coerceIn(0.0, 1.0)))
    }

    private companion object {
        const val EARTH_RADIUS_METERS = 6_371_000.0
    }
}
