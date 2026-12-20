package com.aiyakuaile.tvlive

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SonyZapBufferTest {
    private val deferrals = mutableListOf<Long>()
    private val window = SonyZapBuffer(10_000L) { deferrals.add(it) }

    @Test fun defersOnlyAfterConfirmationAndRestoresLoadingAtDeadline() {
        assertFalse(window.deferNextLoad(9_999, 5_000_000, true, false, 1f))
        assertTrue(window.deferNextLoad(10_000, 5_000_000, true, false, 1f))
        assertTrue(window.deferNextLoad(11_499, 4_000_000, true, false, 1f))
        assertFalse(window.deferNextLoad(11_500, 4_000_000, true, false, 1f))
        assertEquals(listOf(5_000_000L), deferrals)
    }

    @Test fun loadingResumesImmediatelyWhenHeadroomDrops() {
        assertTrue(window.deferNextLoad(10_001, 4_000_000, true, false, 1f))
        assertFalse(window.deferNextLoad(10_002, 3_999_999, true, false, 1f))
        assertFalse(window.deferNextLoad(10_003, 500_000, true, false, 1f))
    }

    @Test fun skipsRebufferPauseAndSpeedChange() {
        assertFalse(window.deferNextLoad(10_010, 6_000_000, true, true, 1f))
        assertFalse(window.deferNextLoad(10_010, 6_000_000, false, false, 1f))
        assertFalse(window.deferNextLoad(10_010, 6_000_000, true, false, 1.02f))
        assertTrue(deferrals.isEmpty())
    }
}
