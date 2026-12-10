package com.aiyakuaile.tvlive

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.ByteArrayDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.hls.HlsDataSourceFactory
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.common.util.UriUtil
import java.util.concurrent.Executors
import android.util.Log
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistParser
import java.io.ByteArrayOutputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

@UnstableApi
internal class SonyImmediateHls(
    uri: Uri, private val upstream: DataSource.Factory, private val request: Int,
) : HlsDataSourceFactory {
    private val discarded = AtomicBoolean()
    private class Body(val data: ByteArray, val finalUri: Uri, val headers: Map<String, List<String>>)
    private class Opened(val source: DataSource, val expectedLength: Long, val prefix: Int)
    private class Candidate(val uri: Uri, val open: CompletableFuture<Opened?> = CompletableFuture())
    private val openingSegment = AtomicReference<Candidate?>()
    private companion object {
        val expiration = Executors.newSingleThreadScheduledExecutor { Thread(it, "iptv-prefetch-expiry") }
        val requests = ThreadPoolExecutor(0, 2, 20, TimeUnit.SECONDS, SynchronousQueue()) {
            Thread(it, "iptv-first-request")
        }
    }

    private val pending = ConcurrentHashMap<Uri, CompletableFuture<Body?>>()

    init {
        val first = CompletableFuture<Body?>()
        pending[uri] = first
        try {
            requests.execute {
                Log.i("TV_PERF", "priority_hls_start request=$request")
                val master = readManifest(uri)
                val child = master?.let(::onlyVariant)
                val next = child?.takeUnless { it == uri || discarded.get() }?.let {
                    CompletableFuture<Body?>().also { future -> pending[it] = future }
                }
                val direct = if (child == null) master?.let(::prepareCandidate) else null
                first.complete(master)
                if (next != null && child != null) {
                    val body = readManifest(child)
                    val candidate = body?.let(::prepareCandidate)
                    next.complete(body)
                    if (candidate != null) openFirstSegment(candidate)
                } else if (direct != null) {
                    openFirstSegment(direct)
                }
            }
        } catch (_: RejectedExecutionException) {
            first.complete(null)
        }
    }

    private fun onlyVariant(body: Body): Uri? {
        return runCatching {
            val parsed = HlsPlaylistParser().parse(body.finalUri, body.data.inputStream()) as? HlsMultivariantPlaylist
            parsed?.variants?.singleOrNull()?.url
        }.getOrNull()
    }

    private fun readManifest(uri: Uri): Body? {
        if (discarded.get()) return null
        val source = upstream.createDataSource()
        return try {
            source.open(DataSpec.Builder().setUri(uri).setFlags(DataSpec.FLAG_ALLOW_GZIP).build())
            val output = ByteArrayOutputStream()
            val block = ByteArray(4096)
            while (!discarded.get()) {
                val n = source.read(block, 0, block.size)
                if (n < 0) break
                if (output.size() + n > 256 * 1024) return null
                output.write(block, 0, n)
            }
            if (discarded.get()) null
            else Body(output.toByteArray(), source.uri ?: uri, source.responseHeaders)
        } catch (_: Exception) {
            null
        } finally {
            runCatching { source.close() }
        }
    }

    private fun prepareCandidate(body: Body): Candidate? {
        if (discarded.get()) return null
        val playlist = runCatching {
            HlsPlaylistParser().parse(body.finalUri, body.data.inputStream()) as? HlsMediaPlaylist
        }.getOrNull() ?: return null
        if (playlist.hasEndTag || playlist.partTargetDurationUs != C.TIME_UNSET ||
            playlist.serverControl.holdBackUs != C.TIME_UNSET || playlist.startOffsetUs != C.TIME_UNSET) return null
        val target = (playlist.durationUs - 3 * playlist.targetDurationUs).coerceAtLeast(0)
        val segment = playlist.segments.lastOrNull { it.relativeStartTimeUs <= target } ?: return null
        if (segment.initializationSegment != null || segment.fullSegmentEncryptionKeyUri != null ||
            segment.hasGapTag || segment.byteRangeLength != C.LENGTH_UNSET.toLong()) return null
        val candidate = Candidate(UriUtil.resolveToUri(playlist.baseUri, segment.url))
        openingSegment.set(candidate)
        if (discarded.get()) {
            openingSegment.compareAndSet(candidate, null)
            candidate.open.complete(null)
            return null
        }
        expiration.schedule({
            if (openingSegment.compareAndSet(candidate, null)) releaseCandidate(candidate)
        }, 2500, TimeUnit.MILLISECONDS)
        return candidate
    }

    private fun releaseCandidate(candidate: Candidate) {
        candidate.open.thenAccept { value -> runCatching { value?.source?.close() } }
    }

    private fun openFirstSegment(candidate: Candidate) {
        if (discarded.get()) {
            candidate.open.complete(null)
            return
        }
        val source = upstream.createDataSource()
        var retained = false
        try {
            val length = source.open(DataSpec(candidate.uri))
            val byte = ByteArray(1)
            if (source.read(byte, 0, 1) == 1) {
                retained = true
                candidate.open.complete(Opened(source, length, byte[0].toInt() and 255))
            }
        } catch (_: Exception) {
        } finally {
            if (!retained) {
                runCatching { source.close() }
                candidate.open.complete(null)
            }
        }
    }

    private fun mediaDataSource(normal: DataSource): DataSource =
        object : DataSource by normal {
            private var active: DataSource = normal
            private var prefix = -1
            override fun open(dataSpec: DataSpec): Long {
                prefix = -1
                val candidate = openingSegment.get()?.takeIf {
                    it.uri == dataSpec.uri && dataSpec.position == 0L && dataSpec.httpRequestHeaders.isEmpty() &&
                        dataSpec.length == C.LENGTH_UNSET.toLong() && dataSpec.httpMethod == DataSpec.HTTP_METHOD_GET
                }
                if (candidate != null && openingSegment.compareAndSet(candidate,null)) {
                    val opened = runCatching { candidate.open.get(3000, TimeUnit.MILLISECONDS) }.getOrNull()
                    if (opened != null) {
                        active = opened.source
                        prefix = opened.prefix
                        Log.i("TV_PERF", "priority_hls_segment_used request=$request")
                        return opened.expectedLength
                    }
                    releaseCandidate(candidate)
                }
                active = normal
                return normal.open(dataSpec)
            }

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                if (prefix >= 0 && length > 0) {
                    buffer[offset] = prefix.toByte()
                    prefix = -1
                    return 1
                }
                return active.read(buffer, offset, length)
            }

            override fun getUri(): Uri? = active.uri
            override fun getResponseHeaders(): Map<String, List<String>> = active.responseHeaders
            override fun close() {
                val source = active
                active = normal
                prefix = -1
                source.close()
            }
        }

    fun discard() {
        discarded.set(true)
        openingSegment.getAndSet(null)?.let(::releaseCandidate)
        pending.values.forEach { it.complete(null) }
        pending.clear()
    }

    override fun createDataSource(dataType: Int): DataSource {
        val source = upstream.createDataSource()
        if (dataType == C.DATA_TYPE_MEDIA) return mediaDataSource(source)
        if (dataType != C.DATA_TYPE_MANIFEST) return source
        return object : DataSource by source {
            private var body: Body? = null
            private var memory: ByteArrayDataSource? = null

            override fun open(dataSpec: DataSpec): Long {
                val future = if (dataSpec.position == 0L && dataSpec.length == C.LENGTH_UNSET.toLong() &&
                    dataSpec.httpRequestHeaders.isEmpty() && dataSpec.httpMethod == DataSpec.HTTP_METHOD_GET) {
                    pending.remove(dataSpec.uri)
                } else null
                val value = future?.let { runCatching { it.get(1500, TimeUnit.MILLISECONDS) }.getOrNull() }
                    ?: return source.open(dataSpec)
                body = value
                Log.i("TV_PERF", "priority_hls_manifest_used request=$request")
                return ByteArrayDataSource(value.data).also { memory = it }.open(dataSpec.withUri(value.finalUri))
            }

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
                (memory ?: source).read(buffer, offset, length)

            override fun getUri(): Uri? = body?.finalUri ?: source.uri

            override fun getResponseHeaders(): Map<String, List<String>> = body?.headers ?: source.responseHeaders

            override fun close() {
                if (memory == null) source.close() else memory?.close()
                memory = null
                body = null
            }
        }
    }
}
