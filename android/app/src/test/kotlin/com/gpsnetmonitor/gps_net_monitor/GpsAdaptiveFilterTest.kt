
package com.gpsnetmonitor.gps_net_monitor

import org.junit.Assert.*
import org.junit.Test

class GpsAdaptiveFilterTest {
    private fun fix(
        eastMeters: Double,
        seconds: Long,
        accuracy: Double = 3.0,
        speed: Double? = null,
        speedAccuracy: Double? = null
    ) = GpsAdaptiveFilter.GpsFix(
        latitude = 0.0,
        longitude = eastMeters / 111_195.0,
        accuracyMeters = accuracy,
        elapsedRealtimeNanos = seconds * 1_000_000_000L,
        speedMetersPerSecond = speed,
        speedAccuracyMetersPerSecond = speedAccuracy
    )

    @Test fun acceptsFirstValidFix() {
        val filter = GpsAdaptiveFilter()
        val result = filter.evaluate(fix(0.0, 1))
        assertTrue(result.accepted)
        assertEquals("first_fix", result.reason)
    }

    @Test fun rejectsInvalidAccuracyAndCoordinates() {
        val filter = GpsAdaptiveFilter()
        assertFalse(filter.evaluate(fix(0.0, 1, accuracy = 151.0)).accepted)
        assertEquals(
            "invalid_coordinates",
            filter.evaluate(GpsAdaptiveFilter.GpsFix(91.0, 0.0, 3.0, 2_000_000_000L)).reason
        )
    }

    @Test fun suppressesSmallStationaryDriftWithoutMovingAnchor() {
        val filter = GpsAdaptiveFilter()
        assertTrue(filter.evaluate(fix(0.0, 1, speed = 0.2, speedAccuracy = 0.2)).accepted)
        filter.evaluate(fix(0.5, 2, speed = 0.2, speedAccuracy = 0.2))
        val drift = filter.evaluate(fix(1.5, 3, speed = 0.2, speedAccuracy = 0.2))
        assertFalse(drift.accepted)
        assertEquals("stationary_drift", drift.reason)
        assertTrue(drift.stationary)
    }

    @Test fun confirmsLargeJumpUsingTwoConsistentFixes() {
        val filter = GpsAdaptiveFilter()
        filter.evaluate(fix(0.0, 1))
        val first = filter.evaluate(fix(500.0, 3))
        assertFalse(first.accepted)
        assertEquals("outlier_waiting_confirmation", first.reason)
        val second = filter.evaluate(fix(505.0, 4))
        assertTrue(second.accepted)
        assertEquals("outlier_confirmed", second.reason)
    }

    @Test fun longGapRequiresReacquisitionConfirmation() {
        val filter = GpsAdaptiveFilter()
        filter.evaluate(fix(0.0, 1))
        val first = filter.evaluate(fix(5000.0, 130))
        assertFalse(first.accepted)
        assertEquals("reacquire_waiting_confirmation", first.reason)
        val second = filter.evaluate(fix(5004.0, 132))
        assertTrue(second.accepted)
        assertEquals("reacquired_after_gap", second.reason)
    }

    @Test fun continuousRawFixesDoNotTriggerFalseReacquisitionWhenAnchorIsHeld() {
        val filter = GpsAdaptiveFilter()
        filter.evaluate(fix(0.0, 1, speed = 0.2, speedAccuracy = 0.2))
        filter.evaluate(fix(0.5, 2, speed = 0.2, speedAccuracy = 0.2))
        filter.evaluate(fix(1.0, 3, speed = 0.2, speedAccuracy = 0.2))

        for (second in 4L..130L) {
            filter.evaluate(fix(1.0, second, speed = 0.2, speedAccuracy = 0.2))
        }

        val firstMoving = filter.evaluate(
            fix(6.0, 131, speed = 1.2, speedAccuracy = 0.3)
        )
        assertFalse(firstMoving.reason == "reacquire_waiting_confirmation")

        var movingTransition = firstMoving
        for (step in 1L..4L) {
            movingTransition = filter.evaluate(
                fix(6.0 + step * 1.2, 131 + step, speed = 1.2, speedAccuracy = 0.3)
            )
        }
        assertTrue(movingTransition.accepted)
        assertFalse(movingTransition.stationary)
    }

    @Test fun rejectsDuplicateOrOutOfOrderFixTime() {
        val filter = GpsAdaptiveFilter()
        filter.evaluate(fix(0.0, 5))
        assertEquals("invalid_fix_time", filter.evaluate(fix(0.0, 5)).reason)
        assertEquals("invalid_fix_time", filter.evaluate(fix(0.0, 4)).reason)
    }
}
