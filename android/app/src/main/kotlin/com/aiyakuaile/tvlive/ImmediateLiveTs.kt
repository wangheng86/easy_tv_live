package com.aiyakuaile.tvlive

import android.net.Uri
import android.os.SystemClock
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/** Reads the live response immediately; the progressive loader adopts that same response. */
@UnstableApi
internal class ImmediateLiveTs(
    private val uri: Uri, private val upstream: DataSource.Factory, private val request: Int, private val trace: FirstAccessTrace?,
) : DataSource.Factory {
    private data class Response(val length: Long, val uri: Uri, val headers: Map<String,List<String>>)
    private data class Chunk(val bytes: ByteArray, val size: Int)
    private val headers = mapOf("Icy-MetaData" to "1")
    private val freeBlocks = ArrayBlockingQueue<ByteArray>(34)
    private val opened = CompletableFuture<Response>()
    private val queue = ArrayBlockingQueue<Chunk>(32)
    private val claimed = AtomicBoolean()
    private val cancelled = AtomicBoolean()
    private val end = Chunk(ByteArray(0), -1)
    @Volatile private var error: IOException? = null
    private val reader = Thread({ pump() }, "iptv-http-$request").apply { start() }

    private fun pump() {
        val source = upstream.createDataSource()
        try {
            Log.i("TV_PERF","ts_http_open request=$request t=${SystemClock.elapsedRealtime()}")
            val size = source.open(DataSpec.Builder().setUri(uri).setHttpRequestHeaders(headers)
                .setFlags(DataSpec.FLAG_ALLOW_CACHE_FRAGMENTATION or DataSpec.FLAG_DONT_CACHE_IF_LENGTH_UNKNOWN).build())
            opened.complete(Response(size,source.uri ?: uri,source.responseHeaders))
            var first = true
            while (!cancelled.get()) {
                val block = freeBlocks.poll() ?: ByteArray(16384)
                val n = source.read(block,0,block.size)
                if (n < 0) break
                if (n == 0) continue
                trace?.received(block,n)
                if (first) {
                    first = false
                    Log.i("TV_PERF","ts_http_body request=$request t=${SystemClock.elapsedRealtime()}")
                }
                queue.put(Chunk(block,n))
            }
        } catch (e: Exception) {
            error = IOException("Live stream read failed", e)
            opened.completeExceptionally(error!!)
        } finally {
            trace?.finishReads()
            runCatching { source.close() }
            if (!cancelled.get()) {
                try { queue.put(end) } catch (_: InterruptedException) { }
            }
        }
    }

    fun retire() { if (!claimed.get()) cancel() }

    fun cancel() {
        if (!cancelled.compareAndSet(false,true)) return
        opened.completeExceptionally(InterruptedIOException("Channel changed"))
        reader.interrupt()
        queue.clear()
        queue.offer(end)
    }

    override fun createDataSource(): DataSource = object : DataSource {
        private var fallback: DataSource? = null
        private var response: Response? = null
        private var chunk: Chunk? = null
        private var offset = 0
        private var adopted = false
        override fun open(spec: DataSpec): Long {
            if (spec.uri != this@ImmediateLiveTs.uri || spec.position != 0L || spec.length != C.LENGTH_UNSET.toLong() ||
                spec.httpMethod != DataSpec.HTTP_METHOD_GET || spec.httpRequestHeaders != headers ||
                !claimed.compareAndSet(false,true)) {
                Log.i("TV_PERF","ts_normal_open request=$request pos=${spec.position} headers=${spec.httpRequestHeaders.keys}")
                if (!claimed.get()) cancel()
                return upstream.createDataSource().also { fallback=it }.open(spec)
            }
            adopted = true
            Log.i("TV_PERF","ts_response_adopt request=$request")
            try {
                return opened.get().also { response=it }.length
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                throw InterruptedIOException()
            } catch (e: ExecutionException) { throw IOException(e.cause) }
        }
        override fun read(dst: ByteArray, off: Int, len: Int): Int {
            fallback?.let { return it.read(dst,off,len) }
            if (len == 0) return 0
            if (cancelled.get()) throw InterruptedIOException("Channel changed")
            val current = chunk ?: try { queue.take().also { chunk=it; offset=0 } }
                catch (_: InterruptedException) { throw InterruptedIOException() }
            if (current === end) { error?.let { throw it }; return -1 }
            val n = minOf(len,current.size-offset)
            current.bytes.copyInto(dst,off,offset,offset+n)
            offset += n
            if (offset == current.size) { freeBlocks.offer(current.bytes); chunk = null }
            return n
        }
        override fun getUri() = fallback?.uri ?: response?.uri
        override fun getResponseHeaders() = fallback?.responseHeaders ?: response?.headers ?: emptyMap()
        override fun addTransferListener(listener: TransferListener) { fallback?.addTransferListener(listener) }
        override fun close() {
            if (adopted) cancel()
            fallback?.close()
            fallback=null; response=null; chunk=null
        }
    }
}
