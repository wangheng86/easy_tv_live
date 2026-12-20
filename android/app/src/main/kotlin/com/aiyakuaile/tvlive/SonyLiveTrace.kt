package com.aiyakuaile.tvlive

import android.os.Handler
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import androidx.media3.exoplayer.hls.HlsDataSourceFactory
import androidx.media3.exoplayer.upstream.DefaultAllocator
import java.util.concurrent.atomic.AtomicInteger

/** Count network reads at the underlying source, before any HLS prefetch handoff. */
@UnstableApi
internal class SonyLiveTransfers(
    private val upstream: DataSource.Factory,
    @Volatile var request: Int,
) : HlsDataSourceFactory {
    val bytes = SonyMediaBytes()
    private val playlists = AtomicInteger()
    private val segments = AtomicInteger()

    // A listener belongs to one underlying data source. A source can be reopened
    // for later segments, or handed from the prefetch worker to a Media3 loader.
    private inner class Listener(private val media: Boolean) : TransferListener {
        private var index = 0
        private var started = 0L
        private var opened = 0L

        override fun onTransferInitializing(source: DataSource, spec: DataSpec, isNetwork: Boolean) {
            val counter = if (media) segments else playlists
            index = if (isNetwork) counter.incrementAndGet() else 0
            if (index in 1..2) started = SystemClock.elapsedRealtime()
        }

        override fun onTransferStart(source: DataSource, spec: DataSpec, isNetwork: Boolean) {
            if (index in 1..2) opened = SystemClock.elapsedRealtime()
        }

        override fun onTransferEnd(source: DataSource, spec: DataSpec, isNetwork: Boolean) {}

        override fun onBytesTransferred(source: DataSource, spec: DataSpec, isNetwork: Boolean, count: Int) {
            if (!isNetwork || count <= 0) return
            val now = SystemClock.elapsedRealtime()
            if (media) bytes.received(count, now)
            if (index in 1..2) {
                val kind = if (media) "segment" else "manifest"
                Log.i("TV_PERF", "live_first_byte request=$request kind=$kind index=$index " +
                    "startMs=$started openMs=${opened - started} firstByteMs=${now - started}")
                index = 0
            }
        }
    }

    override fun createDataSource(dataType: Int): DataSource = upstream.createDataSource().also {
        if (dataType == C.DATA_TYPE_MEDIA || dataType == C.DATA_TYPE_MANIFEST) {
            it.addTransferListener(Listener(dataType == C.DATA_TYPE_MEDIA))
        }
    }
}

/** Owned by one live media source. Player getters and scheduling stay on its application looper. */
@UnstableApi
internal class SonyLiveTrace(
    private val handler: Handler,
    private val player: Player,
    private val allocator: DefaultAllocator?,
    private val transfers: SonyLiveTransfers,
) {
    var request: Int by transfers::request
    private var visibleMs: Long? = null
    private var pending = false
    private var underrunLogged = false

    fun presented() {
        val base = SystemClock.uptimeMillis()
        visibleMs = SystemClock.elapsedRealtime()
        pending = true
        snapshot("visible", advance = true)
        // Anchor all deadlines to PixelCopy success, independent of callback delays.
        for (offset in intArrayOf(200, 500, 1000, 2000)) {
            handler.postAtTime({
                snapshot("after_$offset", advance = true)
                if (offset == 2000) pending = false
            }, this, base + offset)
        }
    }

    fun cancel() {
        handler.removeCallbacksAndMessages(this)
        if (pending) snapshot("leaving")
        pending = false
    }

    fun underrun() {
        if (underrunLogged) return
        underrunLogged = true
        snapshot("first_underrun")
    }

    fun snapshot(
        stage: String,
        bufferedMs: Long = player.totalBufferedDuration,
        renderMs: Long? = null,
        advance: Boolean = false,
    ) {
        val now = SystemClock.elapsedRealtime()
        val traffic = transfers.bytes.sample(now, advance)
        val since = visibleMs?.let { now - it }
        val state = when (player.playbackState) {
            Player.STATE_READY -> "ready"
            Player.STATE_BUFFERING -> "buffering"
            Player.STATE_ENDED -> "ended"
            else -> "idle"
        }
        val render = if (renderMs == null) "" else " renderMs=$renderMs callbackLagMs=${now - renderMs}"
        Log.i("TV_PERF", "live_buffer request=$request stage=$stage t=$now$render " +
            "sinceVisibleMs=${since ?: "na"} bufferedMs=$bufferedMs allocatedBytes=${allocator?.totalBytesAllocated} " +
            "state=$state playing=${player.isPlaying} loading=${player.isLoading} " +
            "mediaBytes=${traffic.total} lastByteAgoMs=${traffic.ageMs ?: "na"} " +
            "windowMs=${traffic.intervalMs ?: "na"} windowBytes=${traffic.delta ?: "na"} " +
            "downloadKbps=${traffic.kbps ?: "na"}")
    }
}
