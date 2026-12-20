package com.aiyakuaile.tvlive

import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class StreamFormatLookupTest {
    private val original = "https://tv.example/live.m3u8?id=8&path=a%7Eb%7Ec%2Fd"
    private val fromDart = "https://tv.example/live.m3u8?id=8&path=a~b~c%2Fd"

    private fun hash(uri: String) = MessageDigest.getInstance("SHA-256")
        .digest(uri.toByteArray()).joinToString("") { "%02x".format(it) }

    @Test fun matchesPlaylistAndDartSpellings() {
        val formats = mapOf(hash(original) to "video/hevc")
        assertEquals("video/hevc", lookupStreamMime(formats, original))
        assertEquals("video/hevc", lookupStreamMime(formats, fromDart))
    }

    @Test fun exactMatchTakesPrecedence() {
        val formats = mapOf(hash(original) to "video/hevc", hash(fromDart) to "video/avc")
        assertEquals("video/avc", lookupStreamMime(formats, fromDart))
    }

    @Test fun differentChannelsAndReservedEscapesRemainDistinct() {
        val formats = mapOf(hash(original) to "video/avc")
        assertNull(lookupStreamMime(formats, fromDart.replace("id=8", "id=9")))
        assertNull(lookupStreamMime(formats, fromDart.replace("%2F", "/")))
        assertNull(lookupStreamMime(formats, fromDart.replace("~", "%257E")))
    }
}
