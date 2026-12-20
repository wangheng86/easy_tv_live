package com.aiyakuaile.tvlive

import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.hls.HlsDataSourceFactory
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.zip.CRC32

/** Only the first live segment. The Media3 reader owns the selected source after handoff. */
@UnstableApi
internal class SonySegmentReader(
    private val request: Int,
    private val source: DataSource,
    private val slot: SonyHlsRace.Slot,
    private val spec: DataSpec,
    private val upstream: HlsDataSourceFactory,
    private val expected: Long,
    private val gone: () -> Boolean,
    prefix: ByteArray,
) : DataSource by source {
    private companion object {
        const val IDLE_NS = 120_000_000L
        val timers = Executors.newSingleThreadScheduledExecutor { Thread(it, "iptv-segment-idle") }
        val pool = Executors.newCachedThreadPool { Thread(it, "iptv-segment-retry") }
    }

    private val lock = Any()
    private val checksum = CRC32().apply { update(prefix) }
    private var consumed = prefix.size.toLong()
    private val retry = SonyHlsRace.Slot(4)
    private var readingSince = 0L
    private var fired = false
    private var closed = false
    private var scheduled = false
    private var backup: DataSource? = null
    private var saved = -1
    private val initial = if (slot.peers.isEmpty()) null else prefix.copyOf(SonyHlsRace.PREFIX)

    init {
        if (initial != null) {
            slot.offer.complete { alt, length, bytes, peer ->
                val accepted = synchronized(lock) {
                    if (length == expected && length >= 0 && initial.contentEquals(bytes.copyOf(initial.size))) {
                        accept(alt, initial.size.toLong(), bytes.last())
                    } else false
                }
                if (accepted) {
                    slot.retire(peer)
                    retry.stop()
                    slot.stop()
                    Log.i("TV_PERF", "segment_handoff request=$request lane=${peer.lane}")
                }
                accepted
            }
        }
    }

    // The blocked read may finish concurrently. Publish the next byte before cancelling it.
    private fun accept(alt: DataSource, position: Long, next: Byte): Boolean {
        if (closed || gone() || backup != null || readingSince == 0L || consumed != position) return false
        saved = next.toInt() and 255
        backup = alt
        fired = true
        return true
    }

    private fun schedule(delay: Long) {
        scheduled = true
        timers.schedule({ tick() }, delay, TimeUnit.NANOSECONDS)
    }

    private fun tick() {
        synchronized(lock) {
            scheduled = false
            if (closed || fired || gone() || readingSince == 0L || consumed == 0L) return
            val remaining = IDLE_NS - (System.nanoTime() - readingSince)
            if (remaining > 0) return schedule(remaining)
            fired = true
            val position = consumed
            val crc = checksum.value
            pool.execute { catchUp(position, crc) }
        }
    }

    private fun catchUp(position: Long, crc: Long) {
        synchronized(lock) {
            if (readingSince == 0L || closed || gone() || backup != null) return
        }
        val alt = upstream.createDataSource(C.DATA_TYPE_MEDIA)
        var adopted = false
        SonyHlsRace.current.set(retry)
        try {
            val size = alt.open(spec)
            if (expected >= 0 && size != expected) return
            val bytes = ByteArray(16384)
            val check = CRC32()
            var rest = position
            while (rest > 0) {
                if (gone()) return
                val count = alt.read(bytes, 0, minOf(bytes.size.toLong(), rest).toInt())
                if (count <= 0) return
                rest -= count
                check.update(bytes, 0, count)
            }
            if (check.value != crc || alt.read(bytes, 0, 1) != 1) return
            adopted = synchronized(lock) { accept(alt, position, bytes[0]) }
            if (adopted) {
                slot.retire()
                slot.stop()
                Log.i("TV_PERF", "segment_idle_handoff request=$request")
            }
        } catch (_: Exception) {
            // The original stream remains usable when a catch-up attempt fails.
        } finally {
            SonyHlsRace.current.remove()
            if (!adopted) {
                retry.stop()
                runCatching { alt.close() }
            }
        }
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        val alt = synchronized(lock) {
            if (!fired && consumed > 0 && (expected < 0 || consumed < expected)) {
                readingSince = System.nanoTime()
                if (!scheduled) schedule(IDLE_NS)
            }
            backup
        }
        if (alt != null) return alt.read(buffer, offset, length)
        val result = runCatching { source.read(buffer, offset, length) }
        val count = result.getOrDefault(-1)
        var retirePeers = false
        val stopRetry = synchronized(lock) {
            readingSince = 0L
            if (saved >= 0) {
                buffer[offset] = saved.toByte()
                saved = -1
                return 1
            }
            if (count > 0) {
                if (initial != null && consumed <= initial.size) {
                    if (consumed + count > initial.size) retirePeers = true
                    else buffer.copyInto(initial, consumed.toInt(), offset, offset + count)
                }
                if (!fired) checksum.update(buffer, offset, count)
                consumed += count.toLong()
            }
            fired
        }
        if (retirePeers) slot.retire()
        if (stopRetry) retry.stop()
        return result.getOrThrow()
    }

    override fun close() {
        val alt = synchronized(lock) {
            closed = true
            readingSince = 0L
            backup
        }
        slot.retire()
        retry.stop()
        try { source.close() } finally { alt?.close() }
    }
}
