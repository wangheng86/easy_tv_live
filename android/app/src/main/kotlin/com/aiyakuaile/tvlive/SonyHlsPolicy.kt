package com.aiyakuaile.tvlive

import java.net.URI
import java.security.MessageDigest

/** Only use the local relay for a live URL matched against the bundled format table. */
internal class SonyHlsPolicy(
    private val channels: Map<String, String>,
    private val relay: String,
    private val peers: List<String>,
) {
    data class Route(val master: String?, val peers: List<String>) {
        fun alternate(url: String): String? {
            if (peers.size != 2 || peers[0] == peers[1]) return null
            val uri = runCatching { URI(url) }.getOrNull() ?: return null
            if (uri.scheme != "http" || uri.port !in listOf(-1, 80) || uri.rawUserInfo != null ||
                uri.rawFragment != null || !uri.rawPath.orEmpty().startsWith("/PLTV/") ||
                !uri.rawPath.endsWith(".ts") || uri.host !in peers) return null
            if (uri.rawQuery?.split('&')?.any { it.substringBefore('=') !in setOf("tenantId", "fmt") } == true) {
                return null
            }
            val other = peers.first { it != uri.host }
            if (!other.matches(Regex("""(?:[0-9]{1,3}\.){3}[0-9]{1,3}"""))) return null
            return url.replaceFirst("http://${uri.host}", "http://$other")
        }
    }

    fun resolve(original: String): Route? {
        val number = lookupStreamMime(channels, original)?.toIntOrNull() ?: return null
        val cached = if (relay.isBlank()) null else runCatching {
            val address = original.substringBefore('?').substringBefore('#')
            val bytes = MessageDigest.getInstance("SHA-256").digest(address.toByteArray())
            val id = bytes.take(16).joinToString("") { "%02x".format(it) }
            "${relay.trimEnd('/')}/PLTV/$id/index.m3u8?direct=1"
        }.getOrNull()
        // CCTV-17, 金色学堂, 游戏风云, 金鹰纪实, 卡酷少儿. Use catalogue IDs,
        // never the position in the currently filtered list.
        return Route(cached, if (number in setOf(17, 26, 31, 71, 74)) peers else emptyList())
    }
}
