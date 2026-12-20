package com.aiyakuaile.tvlive

import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SonyHlsPolicyTest {
    private val source = "http://tv.example/PLTV/one/index.m3u8?key=a%7Eb"
    private val peers = listOf("192.0.2.10", "192.0.2.11")
    private val segment = "http://192.0.2.10:80/PLTV/one/1.ts?fmt=ts&tenantId=1"
    private fun hash(text: String) = MessageDigest.getInstance("SHA-256")
        .digest(text.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun policy(number: Int) =
        SonyHlsPolicy(mapOf(hash(source) to number.toString()), "http://cache.example", peers)

    @Test fun cacheIdOmitsCredentialsButLookupRequiresExactSubscription() {
        val route = policy(17).resolve(source.replace("%7E", "~"))!!
        val id = hash(source.substringBefore('?')).take(32)
        assertEquals("http://cache.example/PLTV/$id/index.m3u8?direct=1", route.master)
        assertNull(policy(17).resolve("$source&playseek=1"))
        assertNull(policy(17).resolve(source.replace("one", "two")))
    }

    @Test fun switchOnlyVerifiedChannelsAndPreserveTheExactSegment() {
        for (number in 1..91) {
            val route = policy(number).resolve(source)!!
            if (number in setOf(17, 26, 31, 71, 74)) {
                val other = segment.replace(peers.first(), peers.last())
                assertEquals(other, route.alternate(segment))
                assertEquals(segment, route.alternate(other))
            } else assertNull(route.alternate(segment))
        }
    }

    @Test fun refuseUnrecognisedEndpointsAndParameters() {
        val route = policy(31).resolve(source)!!
        for (url in listOf(segment.replace(".10:", ".12:"), segment.replace(":80/", ":81/"),
            segment.replace(".ts?", ".m3u8?"), "$segment&token=private",
            segment.replace("//", "//name@"), segment.replace("http:", "https:"))) {
            assertNull(route.alternate(url))
        }
    }
}
