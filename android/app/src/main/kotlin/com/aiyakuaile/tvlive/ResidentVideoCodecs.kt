package com.aiyakuaile.tvlive

import android.media.MediaCodec
import android.content.Context
import android.media.MediaFormat
import android.util.Log
import android.view.Surface
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.mediacodec.SynchronousMediaCodecAdapter
import androidx.media3.exoplayer.video.PlaceholderSurface
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors

/** Foreground-only pool for clear, adaptive AVC/HEVC playback on the Xiaomi TV. */
@UnstableApi
internal class ResidentVideoCodecs(private val context: Context, private val currentTrace: (() -> FirstAccessTrace?)?) : MediaCodecAdapter.Factory {
    private val factory = SynchronousMediaCodecAdapter.Factory()
    private val worker = Executors.newSingleThreadExecutor { Thread(it,"iptv-idle-codec") }
    private data class Entry(
        val codec: MediaCodecAdapter,
        val name: String,
        val mime: String,
        val width: Int,
        val height: Int,
        val parking: PlaceholderSurface,
        val epoch: Int,
        val initial: Format?,
    ) {
        fun destroy() {
            try { codec.release() } finally { parking.release() }
        }
        fun accepts(config: MediaCodecAdapter.Configuration): Boolean {
            val f = config.format
            return name == config.codecInfo.name && f.width in 1..width && f.height in 1..height &&
                f.initializationData.isNotEmpty() &&
                (initial == null || config.codecInfo.canReuseCodec(initial,f).result != 0)
        }
    }
    private val idle = mutableMapOf<String,Entry>()
    private val attempted = mutableSetOf<String>()
    private var epoch = 0
    private var closed = false
    @Volatile var enabled = true
    private var currentMime: String? = null

    @Volatile private var firstReservation: CompletableFuture<Unit>? = null

    @Synchronized fun beginSession() {
        if (!enabled || closed || firstReservation != null) return
        val ready = CompletableFuture<Unit>()
        firstReservation = ready
        // Starting UHD HEVC second can evict a running AVC codec on this driver.
        // Reserve HEVC while the first channel's HTTP request is in flight.
        prepareOther(MimeTypes.VIDEO_H264)
        worker.execute { ready.complete(Unit) }
    }

    @Synchronized fun prepareOther(active: String) {
        if (!enabled || closed || active !in listOf(MimeTypes.VIDEO_H264,MimeTypes.VIDEO_H265)) return
        val other = if (active == MimeTypes.VIDEO_H264) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264
        if (other == MimeTypes.VIDEO_H265 && currentMime == MimeTypes.VIDEO_H264) return
        if (idle.containsKey(other) || !attempted.add(other)) return
        val generation = epoch
        worker.execute {
            var surface: PlaceholderSurface? = null
            try {
                val info = MediaCodecUtil.getDecoderInfos(other,false,false)
                    .firstOrNull { it.hardwareAccelerated && it.adaptive } ?: return@execute
                surface = PlaceholderSurface.newInstance(context,false)
                val width = if (other == MimeTypes.VIDEO_H265) 3840 else 1920
                val height = if (other == MimeTypes.VIDEO_H265) 2160 else 1080
                val format = Format.Builder().setSampleMimeType(other).setWidth(width).setHeight(height).build()
                val media = MediaFormat.createVideoFormat(other,1280,720).apply {
                    setInteger(MediaFormat.KEY_PRIORITY,1)
                    setInteger(MediaFormat.KEY_MAX_WIDTH,width)
                    setInteger(MediaFormat.KEY_MAX_HEIGHT,height)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE,width*height*3/8)
                }
                val config = MediaCodecAdapter.Configuration.createForVideoDecoding(info,media,format,surface,null)
                val entry = Entry(factory.createAdapter(config),info.name,other,width,height,surface,generation,null)
                surface = null
                if (park(entry)) Log.i("TV_PERF","resident_standby_started mime=$other")
            } catch (e: Exception) {
                Log.w("TV_PERF","resident_standby_unavailable mime=$other",e)
            } finally { surface?.release() }
        }
    }

    private fun park(entry: Entry): Boolean {
        synchronized(this) {
            if (enabled && !closed && epoch == entry.epoch && entry.mime != currentMime && entry.mime !in idle) {
                idle[entry.mime] = entry
                return true
            }
        }
        entry.destroy()
        return false
    }

    override fun createAdapter(config: MediaCodecAdapter.Configuration): MediaCodecAdapter {
        val mime = config.format.sampleMimeType
        val output = config.surface
        if (!enabled || output == null || config.crypto != null || !config.codecInfo.adaptive ||
            mime !in listOf(MimeTypes.VIDEO_H264,MimeTypes.VIDEO_H265)) return factory.createAdapter(config)
        val ready = firstReservation ?: return factory.createAdapter(config)
        ready.join()
        val generation: Int
        val entry = synchronized(this) {
            generation=epoch
            currentMime=mime
            idle.remove(mime)
        }
        if (entry != null) {
            if (entry.accepts(config)) {
                try {
                    entry.codec.setOutputSurface(output)
                    Log.i("TV_PERF","resident_hit mime=$mime")
                    return lease(entry,true)
                } catch (e: Exception) { Log.w("TV_PERF","resident_bind_failed",e) }
            }
            entry.destroy()
        }
        val real = factory.createAdapter(config)
        val parking = try { PlaceholderSurface.newInstance(context,false) }
            catch (_: RuntimeException) { return real }
        Log.i("TV_PERF","resident_cold mime=$mime")
        val media=config.mediaFormat
        fun maximum(key: String, fallback: Int) = if (media.containsKey(key)) media.getInteger(key) else fallback
        return lease(Entry(real,config.codecInfo.name,mime!!,
            maximum(MediaFormat.KEY_MAX_WIDTH,config.format.width),
            maximum(MediaFormat.KEY_MAX_HEIGHT,config.format.height),parking,generation,config.format),false)
    }

    private fun lease(entry: Entry, reused: Boolean): MediaCodecAdapter =
        object : MediaCodecAdapter by entry.codec {
            private var released=false
            private var needsOutputFormat=reused
            private var deferredIndex=-1
            private val deferredInfo=MediaCodec.BufferInfo()
            private val trace = currentTrace?.invoke()
            override fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int) {
                if (trace != null && trace.needsInput() && size > 0) {
                    val begin = System.nanoTime()
                    entry.codec.queueInputBuffer(index,offset,size,presentationTimeUs,flags)
                    trace.input(presentationTimeUs,begin,System.nanoTime(),size)
                } else entry.codec.queueInputBuffer(index,offset,size,presentationTimeUs,flags)
            }
            override fun dequeueOutputBufferIndex(info: MediaCodec.BufferInfo): Int {
                if (deferredIndex >= 0) {
                    val index=deferredIndex
                    deferredIndex=-1
                    info.set(deferredInfo.offset,deferredInfo.size,deferredInfo.presentationTimeUs,deferredInfo.flags)
                    return index
                }
                val index=entry.codec.dequeueOutputBufferIndex(info)
                trace?.poll(index,info)
                if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) needsOutputFormat=false
                if (index >= 0 && needsOutputFormat) {
                    deferredIndex=index
                    deferredInfo.set(info.offset,info.size,info.presentationTimeUs,info.flags)
                    needsOutputFormat=false
                    return MediaCodec.INFO_OUTPUT_FORMAT_CHANGED
                }
                return index
            }
            override fun flush() {
                deferredIndex=-1
                entry.codec.flush()
            }
            // Media3 prepends the new stream's parameter sets to its first random-access sample.
            override fun needsReconfiguration() = reused || entry.codec.needsReconfiguration()
            override fun release() {
                if (released) return
                released=true
                synchronized(this@ResidentVideoCodecs) {
                    if (currentMime == entry.mime) currentMime=null
                }
                try {
                    entry.codec.flush()
                    entry.codec.setOutputSurface(entry.parking)
                } catch (_: Exception) {
                    entry.destroy()
                    return
                }
                if (park(entry)) Log.i("TV_PERF","resident_parked mime=${entry.mime}")
            }
        }

    @Synchronized fun clear() {
        firstReservation=null
        epoch++
        attempted.clear()
        currentMime=null
        val old=idle.values.toList()
        idle.clear()
        old.forEach { worker.execute { it.destroy() } }
    }
    @Synchronized fun close() {
        clear()
        closed=true
        worker.shutdown()
    }
}
