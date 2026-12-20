package com.aiyakuaile.tvlive

/** Opt-in experiment. Only defers the next load, never cancels a playing segment. */
internal class SonyZapBuffer(
    private val confirmedMs: Long,
    private val onFirstDeferral: (Long) -> Unit,
) {
    // Called on the playback thread. Media3 rechecks loading while playback advances.
    private var reported = false

    fun deferNextLoad(
        nowMs: Long,
        bufferedUs: Long,
        playWhenReady: Boolean,
        rebuffering: Boolean,
        speed: Float,
    ): Boolean {
        if (nowMs - confirmedMs !in 0L until 1_500L || bufferedUs < 4_000_000L ||
            !playWhenReady || rebuffering || speed != 1f
        ) return false
        if (!reported) {
            reported = true
            onFirstDeferral(bufferedUs)
        }
        return true
    }
}
