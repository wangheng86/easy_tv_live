package com.aiyakuaile.tvlive

import android.content.Context
import android.net.Uri
import androidx.media3.common.util.UnstableApi
import java.security.MessageDigest

@UnstableApi
internal class SonyLiveLaunchCache(context: Context, private val sourceHash: String, private val codecs: String) {
    data class Entry(val serial: Int, val uri: String, val userAgent: String?)

    private val cache = context.getSharedPreferences("sony_live_launch_v1", Context.MODE_PRIVATE)
    private val flutter = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

    fun hint(uri: String): SonyHlsStartupHint? = SonyHlsStartupHint.match(Uri.parse(uri), sourceHash, codecs)

    fun read(): Entry? {
        val uri = cache.getString("uri", null) ?: return null
        val serial = cache.getInt("serial", -1)
        val age = System.currentTimeMillis() - cache.getLong("savedAt", 0)
        val settings = flutter.all
        if (age !in 0..MAX_AGE_MS || serial <= 0 ||
            serial != (settings["flutter.prePlaySerialNum"] as? Number)?.toInt() ||
            cache.getString("subscription", null) != fingerprint(settings) ||
            !(settings["flutter.remoteControlLink"] as? String).isNullOrEmpty()
        ) return null
        return Entry(serial, uri, cache.getString("userAgent", null))
    }

    fun remember(serial: Int?, uri: String, userAgent: String?) {
        val settings = flutter.all
        if (serial == null || hint(uri) == null ||
            !(settings["flutter.remoteControlLink"] as? String).isNullOrEmpty()
        ) {
            if (cache.contains("uri")) cache.edit().clear().apply()
            return
        }
        cache.edit().putInt("serial", serial).putString("uri", uri).putString("userAgent", userAgent)
            .putLong("savedAt", System.currentTimeMillis())
            .putString("subscription", fingerprint(settings)).apply()
    }

    private fun fingerprint(settings: Map<String, *>): String =
        MessageDigest.getInstance("SHA-256")
            .digest(settings["flutter.local_m3u"]?.toString().orEmpty().toByteArray())
            .joinToString("") { "%02x".format(it) }

    private companion object {
        const val MAX_AGE_MS = 24 * 60 * 60 * 1000L
    }
}
