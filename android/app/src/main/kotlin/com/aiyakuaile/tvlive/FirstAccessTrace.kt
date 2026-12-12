package com.aiyakuaile.tvlive

import android.media.MediaCodec
import android.util.Log
import androidx.media3.decoder.DecoderInputBuffer
import java.io.DataOutputStream
import java.io.File

/** Opt-in trace of a single tune. The HTTP pump exclusively owns the prefix and read map. */
internal class FirstAccessTrace(val id: Int, private val dir: File) {
    private val prefix = ByteArray(4 * 1024 * 1024)
    private val ends = IntArray(8192)
    private val times = LongArray(ends.size)
    private var bytes = 0
    private var reads = 0
    private var saved = false

    fun received(block: ByteArray, count: Int) {
        if (saved) return
        val now = System.nanoTime()
        val take = minOf(count, prefix.size - bytes)
        block.copyInto(prefix, bytes, 0, take)
        bytes += take
        ends[reads] = bytes
        times[reads++] = now
        if (reads == ends.size || bytes == prefix.size) finishReads()
    }

    fun finishReads() {
        if (saved || reads == 0) return
        saved = true
        Thread({
            try {
                dir.mkdirs()
                File(dir, "$id.ts").outputStream().use { it.write(prefix, 0, bytes) }
                DataOutputStream(File(dir, "$id.reads").outputStream().buffered()).use { out ->
                    for (i in 0 until reads) { out.writeInt(ends[i]); out.writeLong(times[i]) }
                }
            } catch (e: Exception) {
                Log.w("ZapInput", "r=$id trace file error", e)
            }
        }, "iptv-input-trace").start()
    }

    // Only the playback thread touches sample and codec state.
    private var armed = false
    private var queued = false
    private var codecPts = Long.MIN_VALUE
    private var matchedOutput = false
    private var following = 0
    private var polls = 0
    private var lastPoll = 0L
    private var maxGap = 0L
    fun sample(buffer: DecoderInputBuffer) {
        if (armed || queued || !buffer.isKeyFrame) return
        val b = buffer.data ?: return
        val count = b.remaining()
        if (count < 96) return
        val now = System.nanoTime()
        val anchor = ByteArray(96)
        b.duplicate().apply { position(limit() - anchor.size); get(anchor) }
        val digits = "0123456789abcdef"
        val hex = buildString(192) { for (v in anchor) {
            val x = v.toInt() and 255
            append(digits[x ushr 4]); append(digits[x and 15])
        } }
        armed = true
        Log.i("ZapInput", "sample r=$id ns=$now pts=${buffer.timeUs} size=$count tail=$hex")
    }
    fun needsInput() = armed || queued && !matchedOutput && following < 16
    fun input(pts: Long, begin: Long, end: Long, size: Int) {
        if (armed) {
            armed = false
            queued = true
            codecPts = pts
            lastPoll = end
            Log.i("ZapInput", "queue r=$id ns=$end begin=$begin pts=$pts size=$size")
        } else if (following++ < 16) {
            Log.i("ZapInput", "next r=$id ns=$end pts=$pts")
        }
    }
    fun poll(index: Int, info: MediaCodec.BufferInfo) {
        if (!queued || matchedOutput) return
        val now = System.nanoTime()
        maxGap = maxOf(maxGap, now - lastPoll)
        lastPoll = now
        polls++
        if (index >= 0 && info.flags and (MediaCodec.BUFFER_FLAG_END_OF_STREAM or MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
            matchedOutput = info.presentationTimeUs == codecPts
            Log.i("ZapInput","out r=$id ns=$now pts=${info.presentationTimeUs} match=$matchedOutput polls=$polls maxGapNs=$maxGap")
        }
    }
}
