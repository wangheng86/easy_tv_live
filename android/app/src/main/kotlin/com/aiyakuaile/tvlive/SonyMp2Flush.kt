package com.aiyakuaile.tvlive

import android.media.MediaCodec
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CompletionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** For the synchronous MT5893 MP2 adapter only. All entry points run on the playback thread. */
@UnstableApi
internal class SonyMp2Flush(
    private val codec: MediaCodecAdapter,
    private val measure: Boolean,
    private val duringSwitch: () -> Boolean,
) : MediaCodecAdapter by codec {
    private companion object {
        // Avoid a backlog under rapid zapping. Fall back to normal inline execution if busy.
        val worker = ThreadPoolExecutor(
            0, 1, 15, TimeUnit.SECONDS, SynchronousQueue<Runnable>(),
            { task -> Thread(task, "iptv-mp2-flush") }, ThreadPoolExecutor.CallerRunsPolicy(),
        )
    }

    private var pending: CompletableFuture<Void>? = null

    private fun flushCodec() {
        val start = SystemClock.elapsedRealtime()
        codec.flush()
        if (measure) Log.i("TV_PERF", "audio_flush name=MP2 ms=${SystemClock.elapsedRealtime() - start}")
    }

    override fun flush() {
        // Media3 may flush again on stream replacement before it has queued any input.
        if (pending != null && !ready()) return
        if (duringSwitch()) {
            pending = CompletableFuture.runAsync({ flushCodec() }, worker)
        } else {
            flushCodec()
        }
    }

    private fun awaitFlush() {
        val job = pending ?: return
        pending = null
        try {
            job.join()
        } catch (e: CompletionException) {
            throw (e.cause as? IllegalStateException ?: IllegalStateException("MP2 flush failed", e.cause))
        }
    }

    private fun ready(): Boolean {
        if (pending?.isDone == false) return false
        awaitFlush()
        return true
    }

    // Poll like an empty synchronous codec so Media3 can keep rendering video.
    // No input/output index survives flush, and buffer access requires a fresh index.
    override fun dequeueInputBufferIndex() =
        if (ready()) codec.dequeueInputBufferIndex() else MediaCodec.INFO_TRY_AGAIN_LATER

    override fun dequeueOutputBufferIndex(info: MediaCodec.BufferInfo) =
        if (ready()) codec.dequeueOutputBufferIndex(info) else MediaCodec.INFO_TRY_AGAIN_LATER

    override fun setParameters(params: Bundle) {
        awaitFlush()
        codec.setParameters(params)
    }

    override fun getMetrics() = run {
        awaitFlush()
        codec.metrics
    }

    override fun release() {
        try {
            awaitFlush()
        } finally {
            codec.release()
        }
    }
}
