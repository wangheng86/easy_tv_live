package com.aiyakuaile.tvlive

import android.os.SystemClock
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec

/** Move complete, in-band single-program tables ahead of a leading video PES on live joins. */
@UnstableApi
internal class FccTsDataSource(private val source: DataSource, private val request: Int) : DataSource by source {
    private companion object {
        const val PACKET = 188
        const val PROBE_LIMIT = PACKET * 8192
        const val PROBE_MS = 380L
    }

    private var inspect = false
    private var pending = ByteArray(0)
    private var cursor = 0

    override fun open(dataSpec: DataSpec): Long {
        pending = ByteArray(0)
        cursor = 0
        val length = source.open(dataSpec)
        inspect = dataSpec.position == 0L && length == C.LENGTH_UNSET.toLong()
        return length
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (inspect) {
            inspect = false
            inspectJoin()
        }
        if (cursor >= pending.size) return source.read(buffer, offset, length)
        val count = minOf(length, pending.size - cursor)
        pending.copyInto(buffer, offset, cursor, cursor + count)
        cursor += count
        if (cursor == pending.size) pending = ByteArray(0)
        return count
    }

    private fun inspectJoin() {
        val start = SystemClock.elapsedRealtime()
        var bytes = ByteArray(PACKET * 48)
        var size = 0
        var packet = 0
        val patSection = JoinProgramTable()
        val pmtSection = JoinProgramTable()
        var patPackets = emptyList<Int>()
        var program = -1
        var pmtPid = -1
        var videoPid = -1
        probe@ while (size < PROBE_LIMIT) {
            // Keep an actual leading PES while waiting for late tables. Unknown formats still
            // use the short probe and all allocations remain bounded.
            val budget = if (videoPid >= 0) 850L else PROBE_MS
            if (SystemClock.elapsedRealtime() - start >= budget) break
            if (size == bytes.size) bytes = bytes.copyOf(minOf(PROBE_LIMIT, size * 2))
            val n = source.read(bytes, size, minOf(16384, bytes.size - size))
            if (n <= 0) break
            size += n
            if (bytes[0].toInt() != 0x47) break
            while (packet + PACKET <= size) {
                val p = packet
                packet += PACKET
                if (bytes.u8(p) != 0x47) break@probe
                val flags = bytes.u8(p + 1)
                val control = bytes.u8(p + 3)
                if (flags and 0x80 != 0 || control and 0xd0 != 0x10) continue
                val pid = (flags and 31) * 256 + bytes.u8(p + 2)
                val data = p + 4 + if (control and 32 != 0) 1 + bytes.u8(p + 4) else 0
                if (data >= packet) continue
                val starts = flags and 0x40 != 0
                if (starts && data + 4 <= packet && bytes.u8(data) == 0 &&
                    bytes.u8(data+1) == 0 && bytes.u8(data+2) == 1 && bytes.u8(data+3) in 0xe0..0xef) {
                    if (videoPid < 0) videoPid = pid
                    continue
                }
                if (pid == 0) {
                    val table = patSection.read(bytes,p,data,starts) ?: continue
                    if (table.u8(0) != 0) continue
                    val programs = (8 until table.size - 7 step 4).filter { table.u8(it) != 0 || table.u8(it+1) != 0 }
                    if (programs.size != 1) break@probe
                    val i = programs.single()
                    program = table.u8(i)*256 + table.u8(i+1)
                    val target = table.pid(i+2)
                    if (target != pmtPid) pmtSection.reset()
                    pmtPid = target
                    patPackets = patSection.packets.toList()
                } else if (pid == pmtPid) {
                    val table = pmtSection.read(bytes,p,data,starts) ?: continue
                    if (table.u8(0) != 2 || table.u8(3)*256 + table.u8(4) != program) continue
                    if (videoPid < 0) break@probe
                    var i = 12 + table.low12(10)
                    while (i+5 <= table.size-4) {
                        if (table.pid(i+1) == videoPid && table.u8(i) in listOf(0x1b,0x24)) {
                            val tables = patPackets + pmtSection.packets
                            val sorted = ByteArray(size)
                            var out = 0
                            for (off in tables) {
                                bytes.copyInto(sorted,out,off,off+PACKET)
                                out += PACKET
                            }
                            var from = 0
                            for (off in tables.sorted()) {
                                bytes.copyInto(sorted,out,from,off)
                                out += off-from
                                from = off+PACKET
                            }
                            bytes.copyInto(sorted,out,from,size)
                            pending = sorted
                            Log.i("TV_PERF","fcc_tables_first request=$request pmt_packet=${p/PACKET} wait_ms=${SystemClock.elapsedRealtime()-start}")
                            return
                        }
                        i += 5 + table.low12(i+3)
                    }
                    break@probe
                }
            }
        }
        pending = bytes.copyOf(size)
    }

    private fun ByteArray.u8(at: Int) = this[at].toInt() and 255
    private fun ByteArray.low12(at: Int) = (u8(at) and 15) * 256 + u8(at + 1)
    private fun ByteArray.pid(at: Int) = (u8(at) and 31) * 256 + u8(at + 1)

}
