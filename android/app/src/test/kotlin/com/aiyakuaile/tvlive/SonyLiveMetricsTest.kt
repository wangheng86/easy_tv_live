package com.aiyakuaile.tvlive

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SonyLiveMetricsTest {
    private var us = 0L
    private val reports = mutableListOf<List<Long>>()
    private val overlap = SonyRequestOverlap({ us * 1000 }) { count, first, drained, both ->
        reports.add(listOf(count.toLong(), first, drained, both))
    }

    @Test fun oldFinishedBeforeFirstNewCall() {
        us = 300
        overlap.oldDrained(1)
        us = 1400
        overlap.newBusy()
        overlap.newIdle()
        overlap.newBusy()
        assertEquals(listOf(listOf(1L, 1400L, 300L, 0L)), reports)
    }

    @Test fun reportsOnlyTheIntersectionOfBusyIntervals() {
        us = 200
        overlap.newBusy()
        us = 600
        overlap.newIdle()
        us = 900
        overlap.newBusy()
        us = 1500
        overlap.oldDrained(2)
        us = 1700
        overlap.newIdle()
        assertEquals(listOf(listOf(2L, 200L, 1500L, 1000L)), reports)
    }

    @Test fun oldDrainsDuringGapBetweenNewCalls() {
        us = 100
        overlap.newBusy()
        us = 180
        overlap.newIdle()
        us = 230
        overlap.oldDrained(1)
        assertEquals(listOf(listOf(1L, 100L, 230L, 80L)), reports)
    }

    @Test fun ignoresPrefetchBytesAndKeepsScheduledWindowsAcrossUnderruns() {
        val bytes = SonyMediaBytes()
        assertNull(bytes.sample(0, false).ageMs)
        bytes.received(500_000, 30)
        assertNull(bytes.sample(50, true).kbps)
        bytes.received(200_000, 130)
        assertEquals(16_000L, bytes.sample(150, false).kbps)
        bytes.received(200_000, 220)
        val first = bytes.sample(250, true)
        assertEquals(SonyMediaBytes.Sample(900_000, 30, 200, 400_000, 16_000), first)
        assertNull(bytes.sample(250, false).kbps)
        assertEquals(SonyMediaBytes.Sample(900_000, 330, 300, 0, 0), bytes.sample(550, true))
        bytes.received(50_000, 560)
        // A switch after just 40 ms should use that partial interval, not the next deadline.
        assertEquals(SonyMediaBytes.Sample(950_000, 30, 40, 50_000, 10_000), bytes.sample(590, false))
    }
}
