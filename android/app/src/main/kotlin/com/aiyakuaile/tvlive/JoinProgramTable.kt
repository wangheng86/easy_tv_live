package com.aiyakuaile.tvlive

/** Collect a current, CRC-checked PSI section, including sections split across TS packets. */
internal class JoinProgramTable {
    private val section = ByteArray(1024)
    private var count = 0
    private var wanted = 0
    private var continuity = -1
    val packets = ArrayList<Int>()

    fun read(bytes: ByteArray, packet: Int, payload: Int, start: Boolean): ByteArray? {
        val cc = bytes[packet + 3].toInt() and 15
        val end = packet + 188
        var pos = payload
        if (start) {
            reset()
            if (pos >= end) return null
            pos += 1 + (bytes[pos].toInt() and 255)
        } else {
            if (count == 0 || cc == continuity) return null
            if (cc != (continuity + 1) and 15) { reset(); return null }
        }
        if (pos >= end) return null
        continuity = cc
        packets.add(packet)
        while (pos < end && count < section.size) {
            section[count++] = bytes[pos++]
            if (count == 3) {
                wanted = 3 + ((section[1].toInt() and 15) shl 8) + (section[2].toInt() and 255)
                if (wanted !in 12..section.size) { reset(); return null }
            }
            if (count == wanted) {
                val complete = section.copyOf(count)
                count = 0
                var crc = -1
                for (b in complete) {
                    crc = crc xor ((b.toInt() and 255) shl 24)
                    repeat(8) { crc = if (crc < 0) (crc shl 1) xor 0x04c11db7 else crc shl 1 }
                }
                return complete.takeIf { crc == 0 && it[5].toInt() and 1 == 1 &&
                    it[6].toInt() == 0 && it[7].toInt() == 0 }
            }
        }
        return null
    }
    fun reset() { count = 0; wanted = 0; continuity = -1; packets.clear() }
}
