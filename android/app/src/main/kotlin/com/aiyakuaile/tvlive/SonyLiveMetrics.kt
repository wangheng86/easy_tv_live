package com.aiyakuaile.tvlive

/** One handover. The old calls can only drain after retirement. New calls may
 * overlap each other, or leave gaps between the two playlists and the segment. */
internal class SonyRequestOverlap(
    private val clockNs: () -> Long = System::nanoTime,
    private val report: (active: Int, firstUs: Long, drainedUs: Long, overlapUs: Long) -> Unit,
) {
    private val origin = clockNs()
    private var oldCount = 0
    private var oldEnd = -1L
    private var first = -1L
    private var busySince = -1L
    private var total = 0L
    private var reported = false

    @Synchronized fun oldDrained(count: Int) {
        oldCount = count
        oldEnd = clockNs() - origin
        publishIfReady()
    }

    // Called only on 0 -> 1 and 1 -> 0 transitions of the new tune's active set.
    @Synchronized fun newBusy() {
        if (reported) return
        busySince = clockNs() - origin
        if (first < 0) first = busySince
        publishIfReady()
    }

    @Synchronized fun newIdle() {
        if (reported || busySince < 0) return
        total += clockNs() - origin - busySince
        busySince = -1L
    }

    private fun publishIfReady() {
        if (reported || first < 0 || oldEnd < 0) return
        reported = true
        if (busySince >= 0) total += (oldEnd - busySince).coerceAtLeast(0)
        report(oldCount, first / 1000, oldEnd / 1000, total / 1000)
    }
}

/** One tune. Transfer callbacks run on loader threads, samples on the player looper. */
internal class SonyMediaBytes {
    private var bytes = 0L
    private var lastByteMs = -1L
    private var windowMs = -1L
    private var windowBytes = 0L

    data class Sample(
        val total: Long, val ageMs: Long?, val intervalMs: Long?, val delta: Long?, val kbps: Long?,
    )

    @Synchronized fun received(count: Int, nowMs: Long) {
        if (count <= 0) return
        bytes += count
        lastByteMs = maxOf(lastByteMs, nowMs)
    }

    // Ready/underrun/rebuffer snapshots must not move the scheduled window boundaries.
    @Synchronized fun sample(nowMs: Long, advance: Boolean): Sample {
        val elapsed = if (windowMs >= 0) nowMs - windowMs else null
        val delta = if (elapsed != null) bytes - windowBytes else null
        val rate = if (delta != null && elapsed != null && elapsed > 0) delta * 8 / elapsed else null
        val age = if (lastByteMs >= 0) (nowMs - lastByteMs).coerceAtLeast(0) else null
        if (advance) {
            windowMs = nowMs
            windowBytes = bytes
        }
        return Sample(bytes, age, elapsed, delta, rate)
    }
}
