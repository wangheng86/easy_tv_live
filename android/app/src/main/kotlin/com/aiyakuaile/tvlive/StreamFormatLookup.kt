package com.aiyakuaile.tvlive

import java.security.MessageDigest

internal fun lookupStreamMime(formats: Map<String, String>, uri: String): String? {
    fun lookup(key: String): String? {
        val digest = MessageDigest.getInstance("SHA-256").digest(key.toByteArray(Charsets.UTF_8))
        return formats[digest.joinToString("") { "%02x".format(it) }]
    }

    // The format table hashes the playlist spelling. Dart Uri.parse turns %7E
    // into ~. Only try the alternate spelling for lookup, never for playback.
    return lookup(uri) ?: if ('~' in uri) lookup(uri.replace("~", "%7E")) else null
}
