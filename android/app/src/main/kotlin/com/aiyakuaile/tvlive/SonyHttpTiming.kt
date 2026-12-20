package com.aiyakuaile.tvlive

import okhttp3.Call
import okhttp3.Connection
import okhttp3.EventListener
import okhttp3.Handshake
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.concurrent.atomic.AtomicLong

/** One trace per call, including every connection attempt and HTTP exchange.
 * Log only timing and transport metadata. URLs and exception messages may contain credentials.
 */
internal class SonyHttpTiming(
    private val lifecycle: EventListener,
    call: Call,
    private val emit: (String) -> Unit,
) : EventListener() {
    private companion object {
        val ids = AtomicLong()
    }

    private val id = ids.incrementAndGet()
    private val kind = when (call.request().url.encodedPath.substringAfterLast('.', "").lowercase()) {
        "m3u8" -> "manifest"
        "ts", "m4s", "aac", "mp4" -> "media"
        else -> "other"
    }

    private fun mark(phase: String, details: String = "") {
        val t = System.nanoTime() / 1000
        emit("call=$id kind=$kind phase=$phase tUs=$t$details")
    }

    override fun callStart(call: Call) {
        lifecycle.callStart(call)
        mark("start", " wallMs=${System.currentTimeMillis()}")
    }

    override fun dnsStart(call: Call, domainName: String) = mark("dnsStart")
    override fun dnsEnd(call: Call, domainName: String, inetAddressList: List<InetAddress>) = mark("dnsEnd")
    override fun connectStart(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy) =
        mark("connectStart", " proxy=${proxy.type()}")
    override fun secureConnectStart(call: Call) = mark("tlsStart")
    override fun secureConnectEnd(call: Call, handshake: Handshake?) = mark("tlsEnd")
    override fun connectEnd(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy, protocol: Protocol?) =
        mark("connectEnd")
    override fun connectFailed(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy,
                               protocol: Protocol?, ioe: IOException) =
        mark("connectFailed", " error=${ioe.javaClass.simpleName}")

    override fun connectionAcquired(call: Call, connection: Connection) =
        mark("acquired", " conn=${System.identityHashCode(connection)} local=${connection.socket().localPort}" +
            " protocol=${connection.protocol()}")
    override fun connectionReleased(call: Call, connection: Connection) =
        mark("released", " conn=${System.identityHashCode(connection)}")
    override fun requestHeadersStart(call: Call) = mark("sendStart")
    override fun requestHeadersEnd(call: Call, request: Request) = mark("sendEnd")
    override fun requestFailed(call: Call, ioe: IOException) = mark("sendFailed", " error=${ioe.javaClass.simpleName}")
    override fun responseHeadersStart(call: Call) = mark("headersStart")
    override fun responseHeadersEnd(call: Call, response: Response) = mark("headersEnd", " code=${response.code}")
    override fun responseBodyStart(call: Call) = mark("bodyStart")
    override fun responseBodyEnd(call: Call, byteCount: Long) = mark("bodyEnd", " bytes=$byteCount")
    override fun responseFailed(call: Call, ioe: IOException) = mark("readFailed", " error=${ioe.javaClass.simpleName}")
    override fun canceled(call: Call) = mark("cancel")

    override fun callEnd(call: Call) {
        lifecycle.callEnd(call)
        mark("end")
    }

    override fun callFailed(call: Call, ioe: IOException) {
        lifecycle.callFailed(call, ioe)
        mark("failed", " error=${ioe.javaClass.simpleName}")
    }
}
