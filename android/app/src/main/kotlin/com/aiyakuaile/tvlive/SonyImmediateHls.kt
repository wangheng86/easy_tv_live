package com.aiyakuaile.tvlive

import android.net.Uri
import android.os.SystemClock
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
    uri: Uri, private val upstream: HlsDataSourceFactory, private val request: Int,
    private val route: SonyHlsPolicy.Route?, lastKeyMs: Long,
) : HlsDataSourceFactory {
    // A dedicated HEVC prefix SEI NAL (type 39), payload 147, one byte
    // preferred_transfer_characteristics=18 (HLG), followed by rbsp_trailing_bits.
    @Volatile private var hlgSignalled = false
    fun specifiesHlg(item: String?) = hlgSignalled && item == request.toString()

    private val discarded = AtomicBoolean()
    internal class Body(val data: ByteArray, val finalUri: Uri, val headers: Map<String, List<String>>)
    private class Opened(val source: DataSource, val expectedLength: Long, val prefix: ByteArray, val slot: SonyHlsRace.Slot?)
    private class Candidate(val uri: Uri, val open: CompletableFuture<Opened?> = CompletableFuture())
    private val firstMedia = AtomicBoolean(true)
    private val openingSegment = AtomicReference<Candidate?>()
    private companion object {
        val hlgSei = byteArrayOf(0, 0, 1, 0x4e, 1, 147.toByte(), 1, 18, 0x80.toByte())
        val expiration = Executors.newSingleThreadScheduledExecutor { Thread(it, "iptv-prefetch-expiry") }
        val requests = ThreadPoolExecutor(0, 2, 20, TimeUnit.SECONDS, SynchronousQueue()) {
            Thread(it, "iptv-first-request")
        }
    }

    private val pending = ConcurrentHashMap<Uri, CompletableFuture<Body?>>()

    init {
        val first = CompletableFuture<Body?>()
        pending[uri] = first
        if (route == null) prefetch(uri, first)
        else {
            val now = SystemClock.uptimeMillis()
            val keyMs = lastKeyMs.takeIf { now - it in 0L..299L } ?: now
            try {
                requests.execute {
                    try {
                        loadLive(route.master?.let(Uri::parse) ?: uri, route, keyMs, first)
                    } finally {
                        // An unavailable relay or an unsupported playlist falls through to
                        // the original Media3 request. The MediaItem keeps its original URL.
                        first.complete(null)
                    }
                }
            } catch (_: RejectedExecutionException) { first.complete(null) }
        }
    }

    private fun prefetch(uri: Uri, first: CompletableFuture<Body?>) {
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

    private fun loadLive(uri: Uri, policy: SonyHlsPolicy.Route, keyMs: Long, first: CompletableFuture<Body?>) {
        fun done() = discarded.get() || first.isDone
        val master = SonyHlsRace.manifest {
            readManifest(uri)?.takeIf { onlyVariant(it) != null }
        } ?: return
        if (done()) return
        val child = onlyVariant(master) ?: return
        val body = SonyHlsRace.manifest {
            readManifest(child)?.takeIf { parseMedia(it)?.segments?.isNotEmpty() == true }
        } ?: return
        if (done()) return
        val candidate = parseMedia(body)?.let(::candidateFor) ?: return
        val alternate = policy.alternate(candidate.uri.toString())?.let(Uri::parse)
        val opened = SonyHlsRace.segment(
            keyMs, alternate != null,
            load = { lane ->
                val target = if (lane == 2 && alternate != null) alternate else candidate.uri
                if (done()) null else firstResponse(target)
            },
            retain = { value, other, winner ->
                val bytes = ByteArray(SonyHlsRace.PREFIX + 1)
                bytes[0] = value.prefix[0]
                var n = 1
                while (n < bytes.size && !discarded.get()) {
                    val count = value.source.read(bytes, n, bytes.size - n)
                    if (count <= 0) break
                    n += count
                }
                n == bytes.size && winner.offer.get(1800, TimeUnit.MILLISECONDS)
                    .invoke(value.source, value.expectedLength, bytes, other)
            },
            release = { value -> runCatching { value.source.close() } },
        ) ?: return
        candidate.open.complete(opened)
        if (!done()) {
            pending[child] = CompletableFuture.completedFuture(body)
            retain(candidate) ?: return
            if (first.complete(master)) return
            pending.remove(child)
            if (!openingSegment.compareAndSet(candidate, null)) return
        }
        releaseCandidate(candidate)
    }

    private fun onlyVariant(body: Body): Uri? {
        return runCatching {
            val parsed = HlsPlaylistParser().parse(body.finalUri, body.data.inputStream()) as? HlsMultivariantPlaylist
            parsed?.variants?.singleOrNull()?.url
        }.getOrNull()
    }

    private fun readManifest(uri: Uri): Body? {
        if (discarded.get()) return null
        val source = upstream.createDataSource(C.DATA_TYPE_MANIFEST)
        val started = SystemClock.elapsedRealtime()
        return try {
            source.open(DataSpec.Builder().setUri(uri).setFlags(DataSpec.FLAG_ALLOW_GZIP).build())
            val opened = SystemClock.elapsedRealtime()
            val output = ByteArrayOutputStream()
            val block = ByteArray(4096)
            while (!discarded.get()) {
                val n = source.read(block, 0, block.size)
                if (n < 0) break
                if (output.size() + n > 256 * 1024) return null
                output.write(block, 0, n)
            }
            if (discarded.get()) return null
            traceSlowFetch("manifest", started, opened)
            Body(output.toByteArray(), source.uri ?: uri, source.responseHeaders)
        } catch (_: Exception) {
            null
        } finally {
            runCatching { source.close() }
        }
    }

    private fun traceSlowFetch(kind: String, started: Long, opened: Long) {
        val finished = SystemClock.elapsedRealtime()
        if (finished - started >= 200) {
            Log.i("TV_PERF", "hls_slow_fetch request=$request kind=$kind " +
                "openMs=${opened - started} readMs=${finished - opened}")
        }
    }

    private fun parseMedia(body: Body) = runCatching {
        HlsPlaylistParser().parse(body.finalUri, body.data.inputStream()) as? HlsMediaPlaylist
    }.getOrNull()

    private fun prepareCandidate(body: Body): Candidate? {
        if (discarded.get()) return null
        return parseMedia(body)?.let(::candidateFor)?.let(::retain)
    }

    private fun candidateFor(playlist: HlsMediaPlaylist): Candidate? {
        if (playlist.hasEndTag || playlist.partTargetDurationUs != C.TIME_UNSET ||
            playlist.serverControl.holdBackUs != C.TIME_UNSET || playlist.startOffsetUs != C.TIME_UNSET) return null
        val target = (playlist.durationUs - 3 * playlist.targetDurationUs).coerceAtLeast(0)
        val segment = playlist.segments.lastOrNull { it.relativeStartTimeUs <= target } ?: return null
        if (segment.initializationSegment != null || segment.fullSegmentEncryptionKeyUri != null ||
            segment.hasGapTag || segment.byteRangeLength != C.LENGTH_UNSET.toLong()) return null
        return Candidate(UriUtil.resolveToUri(playlist.baseUri, segment.url))
    }

    private fun retain(candidate: Candidate): Candidate? {
        openingSegment.set(candidate)
        if (discarded.get()) {
            if (openingSegment.compareAndSet(candidate, null)) releaseCandidate(candidate)
            candidate.open.complete(null)
            return null
        }
        expiration.schedule({
            if (openingSegment.compareAndSet(candidate, null)) releaseCandidate(candidate)
        }, 2500, TimeUnit.MILLISECONDS)
        return candidate
    }

    private fun releaseCandidate(candidate: Candidate) {
        // discard() runs on the UI thread. Closing an unclaimed response may drain its body.
        candidate.open.thenAcceptAsync({ value -> runCatching { value?.slot?.retire()
            value?.source?.close() } }, expiration)
    }

    private fun openFirstSegment(candidate: Candidate) {
        candidate.open.complete(firstResponse(candidate.uri))
    }

    private fun firstResponse(uri: Uri, target: Int = 1): Opened? {
        if (discarded.get()) return null
        val source = upstream.createDataSource(C.DATA_TYPE_MEDIA)
        var retained = false
        try {
            val started = SystemClock.elapsedRealtime()
            val length = source.open(DataSpec(uri))
            val opened = SystemClock.elapsedRealtime()
            val bytes = ByteArray(target)
            var n = 0
            while (n < target && !discarded.get()) {
                val count = source.read(bytes, n, target - n)
                if (count < 0) return null
                n += count
            }
            if (n == target && !discarded.get()) {
                traceSlowFetch("segment", started, opened)
                retained = true
                return Opened(source, length, bytes, SonyHlsRace.current.get())
            }
        } catch (_: Exception) {
        } finally {
            if (!retained) runCatching { source.close() }
        }
        return null
    }

    private fun mediaDataSource(normal: DataSource): DataSource =
        object : DataSource by normal {
            private var active: DataSource = normal
            private var prefix: ByteArray? = null
            private var cursor = 0
            private var remaining = 32 * 1024
            private var matched = 0
            private fun inspect(buffer: ByteArray, offset: Int, count: Int) {
                val size = minOf(count, remaining)
                remaining -= size
                for (i in offset until offset + size) {
                    val b = buffer[i]
                    matched = when {
                        b == hlgSei[matched] -> matched + 1
                        b.toInt() == 0 && matched == 2 -> 2
                        b.toInt() == 0 -> 1
                        else -> 0
                    }
                    if (matched == hlgSei.size) {
                        hlgSignalled = true
                        remaining = 0
                        return
                    }
                }
            }

            override fun open(dataSpec: DataSpec): Long {
                prefix = null
                cursor = 0
                val candidate = openingSegment.get()?.takeIf {
                    it.uri == dataSpec.uri && dataSpec.position == 0L && dataSpec.httpRequestHeaders.isEmpty() &&
                        dataSpec.length == C.LENGTH_UNSET.toLong() && dataSpec.httpMethod == DataSpec.HTTP_METHOD_GET
                }
                if (candidate != null && openingSegment.compareAndSet(candidate,null)) {
                    val opened = runCatching { candidate.open.get(3000, TimeUnit.MILLISECONDS) }.getOrNull()
                    if (opened != null) {
                        active = if (route != null && opened.slot!=null && firstMedia.compareAndSet(true,false))
                            SonySegmentReader(request,opened.source,opened.slot,DataSpec(candidate.uri),upstream,
                                opened.expectedLength,{ discarded.get() },opened.prefix)
                        else opened.source
                        prefix = opened.prefix
                        Log.i("TV_PERF", "priority_hls_segment_used request=$request bytes=${opened.prefix.size}")
                        return opened.expectedLength
                    }
                    releaseCandidate(candidate)
                }
                active = normal
                if(route != null && dataSpec.position==0L && dataSpec.httpMethod==DataSpec.HTTP_METHOD_GET &&
                    dataSpec.length==C.LENGTH_UNSET.toLong() && firstMedia.compareAndSet(true,false)) {
                    val owner=SonyHlsRace.Slot(0)
                    SonyHlsRace.current.set(owner)
                    try {
                        val len=normal.open(dataSpec)
                        active=SonySegmentReader(request,normal,owner,dataSpec,upstream,len,{ discarded.get() },ByteArray(0))
                        return len
                    } finally { SonyHlsRace.current.remove() }
                }
                return normal.open(dataSpec)
            }

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                val bytes = prefix
                if (bytes != null && length > 0) {
                    val n = minOf(length, bytes.size - cursor)
                    bytes.copyInto(buffer, offset, cursor, cursor + n)
                    // Keep the pre-existing HEVC scanner behavior, starting at byte two.
                    val skip = if (cursor == 0) 1 else 0
                    if (n > skip && remaining > 0 && !hlgSignalled) inspect(buffer, offset + skip, n - skip)
                    cursor += n
                    if (cursor == bytes.size) prefix = null
                    return n
                }
                val count = active.read(buffer, offset, length)
                if (remaining > 0 && count > 0 && !hlgSignalled) inspect(buffer, offset, count)
                return count
            }

            override fun getUri(): Uri? = active.uri
            override fun getResponseHeaders(): Map<String, List<String>> = active.responseHeaders
            override fun close() {
                val source = active
                active = normal
                prefix = null
                cursor = 0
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
        val source = upstream.createDataSource(dataType)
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
                val value = future?.let {
                    runCatching { it.get(1500, TimeUnit.MILLISECONDS) }.getOrElse { _ ->
                        it.complete(null)
                        null
                    }
                }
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
