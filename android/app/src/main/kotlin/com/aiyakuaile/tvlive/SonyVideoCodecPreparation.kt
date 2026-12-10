package com.aiyakuaile.tvlive

import android.content.Context
import android.media.MediaCodec
import android.media.MediaFormat
import android.view.Surface
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.SynchronousMediaCodecAdapter
import androidx.media3.exoplayer.video.PlaceholderSurface
import org.json.JSONArray
import java.security.MessageDigest
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@UnstableApi
internal class SonyVideoCodecPreparation(private val context: Context) : SynchronousMediaCodecAdapter.Factory() {
    private data class Allocation(
        val name: String,
        val request: Int,
        val cancelled: AtomicBoolean = AtomicBoolean(),
        val result: CompletableFuture<MediaCodec?> = CompletableFuture(),
    )

    private data class CodecConfig(
        val codecInfo: MediaCodecInfo,
        val mediaFormat: MediaFormat,
        val format: Format,
    )

    private data class Early(
        val allocation: Allocation,
        val config: CodecConfig,
        val destination: Surface,
        val result: CompletableFuture<MediaCodecAdapter?> = CompletableFuture(),
    )

    private val configurations = object : LinkedHashMap<String, CodecConfig>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CodecConfig>?): Boolean =
            size > 96
    }
    private var sourceUri: String? = null
    private var early: Early? = null
    private var placeholder: PlaceholderSurface? = null
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "iptv-codec") }
    private var pending: Allocation? = null
    private val formats by lazy {
        runCatching {
            val entries = context.assets.open("iptv_stream_formats.json")
                .bufferedReader().use { JSONArray(it.readText()) }
            buildMap {
                for (i in 0 until entries.length()) {
                    val entry = entries.getJSONObject(i)
                    val mime = when (entry.optJSONObject("video")?.optString("codec_name")) {
                        "h264" -> MimeTypes.VIDEO_H264
                        "hevc" -> MimeTypes.VIDEO_H265
                        else -> continue
                    }
                    for (field in listOf("url_sha256", "direct_url_sha256")) {
                        val hash = entry.optString(field)
                        if (hash.isNotEmpty()) put(hash, mime)
                    }
                }
            }
        }.getOrElse { emptyMap() }
    }

    private fun mimeFor(uri: String): String? {
        val hash = MessageDigest.getInstance("SHA-256").digest(uri.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return formats[hash]
    }

    fun recognizes(uri: String): Boolean = mimeFor(uri) != null

    @Synchronized
    fun identify(uri: String?) { sourceUri = uri }

    fun prepare(request: Int, uri: String, currentMime: String) {
        val targetMime = mimeFor(uri) ?: return
        if (targetMime == currentMime) return
        val name = if (targetMime == MimeTypes.VIDEO_H264) {
            "OMX.MTK.VIDEO.DECODER.AVC"
        } else {
            "OMX.MTK.VIDEO.DECODER.HEVC"
        }
        val allocation = Allocation(name, request)
        synchronized(this) { pending = allocation }
        worker.execute {
            val start = SystemClock.elapsedRealtime()
            val codec = if (allocation.cancelled.get()) null
                else runCatching { MediaCodec.createByCodecName(name) }.getOrNull()
            allocation.result.complete(codec)
            if (codec != null) {
                Log.i("TV_PERF", "codec_preallocated request=$request ms=${SystemClock.elapsedRealtime() - start}")
            }
        }
    }

    fun prepareSurface(destination: Surface) {
        val candidate = synchronized(this) {
            val allocation = pending ?: return
            val uri = sourceUri ?: return
            val config = configurations[uri]?.takeIf { it.codecInfo.name == allocation.name } ?: return
            pending = null
            Early(allocation, config, destination).also { early = it }
        }
        worker.execute {
            val codec = candidate.allocation.result.join()
            if (codec == null) {
                candidate.result.complete(null)
                return@execute
            }
            if (candidate.allocation.cancelled.get() || !destination.isValid) {
                runCatching { codec.release() }
                candidate.result.complete(null)
                return@execute
            }
            val dummy = runCatching {
                placeholder ?: PlaceholderSurface.newInstance(context, false).also { placeholder = it }
            }.getOrNull()
            if (dummy == null) {
                runCatching { codec.release() }
                candidate.result.complete(null)
                return@execute
            }
            val config = candidate.config
            val offscreen = MediaCodecAdapter.Configuration.createForVideoDecoding(
                config.codecInfo, MediaFormat(config.mediaFormat), config.format, dummy, null,
            )
            val start = SystemClock.elapsedRealtime()
            val adapter = runCatching { configure(codec, offscreen) }.getOrNull()
            Log.i("TV_PERF", "codec_early_config request=${candidate.allocation.request} " +
                "ms=${SystemClock.elapsedRealtime() - start} ready=${adapter != null}")
            candidate.result.complete(adapter)
        }
    }

    private fun configure(codec: MediaCodec, config: MediaCodecAdapter.Configuration): MediaCodecAdapter =
        object : SynchronousMediaCodecAdapter.Factory() {
            override fun createCodec(configuration: MediaCodecAdapter.Configuration) = codec
        }.createAdapter(config)

    private fun matches(candidate: Early, actual: MediaCodecAdapter.Configuration): Boolean {
        val cached = candidate.config
        val expectedData = cached.format.initializationData
        val actualData = actual.format.initializationData
        return candidate.destination === actual.surface && cached.codecInfo.name == actual.codecInfo.name &&
            cached.mediaFormat.toString() == actual.mediaFormat.toString() &&
            expectedData.size == actualData.size &&
            expectedData.indices.all { expectedData[it].contentEquals(actualData[it]) }
    }

    private fun abandon(candidate: Early) {
        candidate.allocation.cancelled.set(true)
        worker.execute { runCatching { candidate.result.join()?.release() } }
    }

    private fun takeStartedCodec(actual: MediaCodecAdapter.Configuration): MediaCodecAdapter? {
        val candidate = synchronized(this) {
            sourceUri?.let { uri ->
                configurations[uri] = CodecConfig(actual.codecInfo, MediaFormat(actual.mediaFormat), actual.format)
            }
            early.also { early = null }
        } ?: return null
        if (!matches(candidate, actual)) {
            abandon(candidate)
            return null
        }
        val adapter = candidate.result.join() ?: return null
        val output = actual.surface
        if (output != null && output.isValid) {
            try {
                adapter.setOutputSurface(output)
                Log.i("TV_PERF", "codec_early_config_used request=${candidate.allocation.request}")
                return adapter
            } catch (_: Exception) {
                Log.i("TV_PERF", "codec_early_surface_retry request=${candidate.allocation.request}")
            }
        }
        runCatching { adapter.release() }
        return null
    }

    override fun createAdapter(configuration: MediaCodecAdapter.Configuration): MediaCodecAdapter {
        if (configuration.crypto == null && MimeTypes.isVideo(configuration.format.sampleMimeType)) {
            takeStartedCodec(configuration)?.let { return it }
        }
        val allocation = synchronized(this) {
            pending?.takeIf { it.name == configuration.codecInfo.name && configuration.crypto == null }
                ?.also { pending = null }
        } ?: return super.createAdapter(configuration)
        val codec = allocation.result.join() ?: return super.createAdapter(configuration)
        return try {
            configure(codec, configuration).also {
                Log.i("TV_PERF", "codec_preallocation_used request=${allocation.request}")
            }
        } catch (_: Exception) {
            // The adapter factory releases the codec if configuration or start fails.
            Log.i("TV_PERF", "codec_preallocation_retry request=${allocation.request}")
            super.createAdapter(configuration)
        }
    }

    fun clear() {
        synchronized(this) { early.also { early = null } }?.let(::abandon)
        val allocation = synchronized(this) { pending.also { pending = null } } ?: return
        allocation.cancelled.set(true)
        worker.execute { runCatching { allocation.result.join()?.release() } }
    }

    fun dispose() {
        clear()
        worker.execute { placeholder?.release() }
        worker.shutdown()
    }
}
