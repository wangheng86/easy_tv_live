package com.aiyakuaile.tvlive

import okhttp3.Call
import okhttp3.Callback
import okhttp3.Request
import okhttp3.Response
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit.SECONDS

class SonyLiveHttpTest {
    private val server = MockWebServer()

    @After fun shutdown() = server.shutdown()

    private fun SonyLiveHttp.call(path: String): Call =
        newCall(Request.Builder().url(server.url(path)).build())

    @Test fun traceSeparatesRedirectsAndReusedConnectionsWithoutLoggingUrls() {
        val lines = java.util.concurrent.CopyOnWriteArrayList<String>()
        val client = SonyLiveHttp(trace = { lines.add(it) })
        server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/private.m3u8?key=secret"))
        server.enqueue(MockResponse().setBody("playlist"))
        server.enqueue(MockResponse().setBody("video"))
        client.call("/original.m3u8?key=secret").execute().use { assertEquals("playlist", it.body!!.string()) }
        client.call("/private.ts?key=secret").execute().use { assertEquals("video", it.body!!.string()) }

        val calls = lines.groupBy { it.substringBefore(' ') }.values.toList()
        assertEquals(2, calls.size)
        assertEquals(1, lines.count { "phase=connectStart " in it })
        // The same-host redirect retains its connection within the first call.
        val acquired = lines.filter { "phase=acquired " in it && " local=" in it }
        assertEquals(2, acquired.size)
        assertEquals(acquired.first().substringAfter("conn="), acquired.last().substringAfter("conn="))
        assertEquals(2, calls.first().count { "phase=sendEnd " in it })
        assertEquals(listOf("302", "200"), calls.first().filter { "phase=headersEnd " in it }
            .map { it.substringAfter("code=") })
        assertTrue(calls.first().all { "kind=manifest " in it })
        assertTrue(calls.last().all { "kind=media " in it })
        assertTrue(lines.none { "secret" in it || "private" in it || "original" in it })
        assertEquals(0, client.retireAndCount().get(2, SECONDS))
    }

    @Test fun tracingPreservesCancellationAndRetirement() {
        val lines = java.util.concurrent.CopyOnWriteArrayList<String>()
        val client = SonyLiveHttp(trace = { lines.add(it) })
        server.enqueue(MockResponse().setBody("1").setHeader("Content-Length", "5"))
        val call = client.call("/movie.ts")
        call.execute().use { response ->
            val stream = response.body!!.byteStream()
            assertEquals('1'.code, stream.read())
            val drained = client.retireAndCount()
            assertThrows(IOException::class.java) { stream.read() }
            assertEquals(1, drained.get(2, SECONDS))
        }
        assertTrue(lines.any { "phase=cancel " in it })
        assertTrue(lines.any { "phase=failed " in it })
    }

    private fun SonyLiveHttp.retireAndCount(): CompletableFuture<Int> {
        val drained = CompletableFuture<Int>()
        retire { drained.complete(it) }
        return drained
    }

    @Test fun switchCancelsPendingManifestAndClaimedSegmentWithoutAffectingNewTune() {
        // Return one byte and hold the connection open, as after first-segment prefetch.
        server.enqueue(MockResponse().setBody("x").setHeader("Content-Length", "4096"))
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
        server.enqueue(MockResponse().setBody("new channel"))
        val previous = SonyLiveHttp()
        val segment = previous.call("/first.ts")
        val manifest = previous.call("/refresh.m3u8")
        val failed = CompletableFuture<Boolean>()
        segment.execute().use { response ->
            val stream = response.body!!.byteStream()
            assertEquals('x'.code, stream.read())
            val blockedRead = CompletableFuture.supplyAsync {
                assertThrows(IOException::class.java) { stream.read() }
            }
            assertNotNull(server.takeRequest(2, SECONDS))
            manifest.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) { failed.complete(call.isCanceled()) }
                override fun onResponse(call: Call, response: Response) {
                    response.close()
                    failed.complete(false)
                }
            })
            assertNotNull(server.takeRequest(2, SECONDS))
            val drained = previous.retireAndCount()
            SonyLiveHttp().call("/next.m3u8").execute().use {
                assertEquals("new channel", it.body!!.string())
            }
            assertTrue(failed.get(2, SECONDS))
            assertNotNull(blockedRead.get(2, SECONDS))
            assertTrue(segment.isCanceled())
            assertEquals(2, drained.get(2, SECONDS))
        }
    }

    @Test fun newChannelHasItsOwnDispatcherEvenBeforeOldRequestsFinish() {
        val previous = SonyLiveHttp()
        fun enqueue(call: Call): CompletableFuture<String> {
            val result = CompletableFuture<String>()
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) { result.completeExceptionally(e) }
                override fun onResponse(call: Call, response: Response) {
                    response.use { result.complete(it.body!!.string()) }
                }
            })
            return result
        }
        try {
            // Fill OkHttp's default five asynchronous requests per host.
            repeat(5) {
                server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
                enqueue(previous.call("/old-$it.ts"))
                assertNotNull(server.takeRequest(2, SECONDS))
            }
            server.enqueue(MockResponse().setBody("ready"))
            val current = enqueue(SonyLiveHttp().call("/current.m3u8"))
            assertEquals("ready", current.get(2, SECONDS))
        } finally {
            assertEquals(5, previous.retireAndCount().get(2, SECONDS))
        }
    }

    @Test fun staleRetryAndCallCreatedBeforeSwitchNeverReachServer() {
        val previous = SonyLiveHttp()
        val created = previous.call("/prepared.ts")
        assertEquals(0, previous.retireAndCount().get(2, SECONDS))
        previous.retire { throw AssertionError("Retired twice") }
        for (call in listOf(created, previous.call("/retry.ts"))) {
            assertThrows(IOException::class.java) { call.execute().close() }
            assertTrue(call.isCanceled())
        }
        assertEquals(0, server.requestCount)
    }

    @Test fun completedCallsAreReleasedAndCurrentChannelCanKeepReading() {
        server.enqueue(MockResponse().setBody("finished"))
        server.enqueue(MockResponse().setBody("current"))
        val old = SonyLiveHttp()
        old.call("/previous.ts").execute().use { assertEquals("finished", it.body!!.string()) }
        val current = SonyLiveHttp()
        current.call("/current.ts").execute().use {
            assertEquals(0, old.retireAndCount().get(2, SECONDS))
            assertEquals("current", it.body!!.string())
        }
        assertEquals(0, current.retireAndCount().get(2, SECONDS))
    }
}
