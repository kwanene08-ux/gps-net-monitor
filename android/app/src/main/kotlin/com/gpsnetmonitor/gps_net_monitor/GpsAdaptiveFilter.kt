package com.gpsnetmonitor.gps_net_monitor

import android.location.Location
import kotlin.math.max

/**
 * New native adaptive GPS filter.
 * Does not reuse the previous Dart anti-jump algorithm.
 * Accepted coordinates are kept raw; no smoothing is applied.
 */
class GpsAdaptiveFilter {

    data class Decision(
        val accepted: Boolean,
        val reason: String,
        val stationary: Boolean
    )

    private var lastAccepted: Location? = null
    private var pendingOutlier: Location? = null
    private var stationary = false

    fun reset() {
        lastAccepted = null
        pendingOutlier = null
        stationary = false
    }

    fun evaluate(location: Location): Decision {
        val accuracy = if (location.hasAccuracy()) {
            location.accuracy
        } else {
            return Decision(false, "missing_accuracy", stationary)
        }

        if (!accuracy.isFinite() || accuracy <= 0f || accuracy > 150f) {
            return Decision(false, "accuracy_out_of_range", stationary)
        }

        val previous = lastAccepted

        if (previous == null) {
            lastAccepted = Location(location)
            pendingOutlier = null
            return Decision(true, "first_fix", stationary)
        }

        val elapsedNs =
            location.elapsedRealtimeNanos - previous.elapsedRealtimeNanos

        if (elapsedNs <= 0L) {
            return Decision(false, "invalid_fix_time", stationary)
        }

        val elapsedSeconds = elapsedNs / 1_000_000_000.0

        // A long interruption starts a new tracking segment.
        if (elapsedSeconds > 120.0) {
            lastAccepted = Location(location)
            pendingOutlier = null
            return Decision(true, "recovered_after_gap", stationary)
        }

        val distance = previous.distanceTo(location).toDouble()
        val reportedSpeed = if (location.hasSpeed() &&
            location.speed.isFinite() && location.speed >= 0f
        ) {
            location.speed.toDouble()
        } else {
            distance / elapsedSeconds
        }

        // Motion state uses hysteresis to avoid rapid state switching.
        if (!stationary && reportedSpeed < 0.8) {
            stationary = true
        } else if (stationary && reportedSpeed > 1.8) {
            stationary = false
        }

        // Suppress small stationary GPS drift without moving the anchor.
        val stationaryDriftLimit = max(
            4.0,
            accuracy.toDouble() * 0.35
        )

        if (stationary &&
            reportedSpeed < 1.2 &&
            distance <= stationaryDriftLimit
        ) {
            pendingOutlier = null
            return Decision(false, "stationary_drift", true)
        }

        // Adaptive physical movement boundary with an accuracy allowance.
        val accuracyAllowance = max(
            12.0,
            (previous.accuracy.toDouble() + accuracy.toDouble()) * 1.5
        )
        val maximumDistance =
            (55.0 * elapsedSeconds) + accuracyAllowance

        if (distance > maximumDistance) {
            val candidate = pendingOutlier

            if (candidate != null) {
                val candidateAge =
                    (location.elapsedRealtimeNanos -
                        candidate.elapsedRealtimeNanos) / 1_000_000_000.0

                val candidateDistance = candidate.distanceTo(location).toDouble()
                val confirmationRadius = max(
                    20.0,
                    (candidate.accuracy.toDouble() + accuracy.toDouble()) * 2.0
                )

                if (candidateAge in 0.0..15.0 &&
                    candidateDistance <= confirmationRadius
                ) {
                    lastAccepted = Location(location)
                    pendingOutlier = null
                    return Decision(true, "outlier_confirmed", stationary)
                }
            }

            pendingOutlier = Location(location)
            return Decision(false, "outlier_waiting_confirmation", stationary)
        }

        lastAccepted = Location(location)
        pendingOutlier = null
        return Decision(true, "normal_fix", stationary)
    }
}
