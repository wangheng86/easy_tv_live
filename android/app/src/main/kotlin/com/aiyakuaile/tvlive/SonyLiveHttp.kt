package com.aiyakuaile.tvlive

import okhttp3.Call
import okhttp3.Dispatcher
import okhttp3.EventListener
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Owns the HTTP calls for one live tune, including response bodies handed off to Media3. */
internal class SonyLiveHttp(
    private val overlap: SonyRequestOverlap? = null,
    private val trace: ((String) -> Unit)? = null,
) : Call.Factory, EventListener() {
    private companion object {
        // Initialize on the loader thread. Keep the original 8 s connect/read timeouts.
        val transport by lazy {
            OkHttpClient.Builder()
                .connectTimeout(8, TimeUnit.SECONDS)
                .readTimeout(8, TimeUnit.SECONDS)
                .build()
        }
        val cancellations = Executors.newSingleThreadExecutor { Thread(it, "iptv-cancel-http") }
    }

    // Share idle connections and worker threads, but never queue behind a previous
    // channel's per-host limit while its sockets or DNS lookups are still unwinding.
    private val client by lazy {
        transport.newBuilder()
            .dispatcher(Dispatcher(transport.dispatcher.executorService))
            .eventListenerFactory { call ->
                if (trace == null) this else SonyHttpTiming(this, call, trace)
            }
            .build()
    }
    private val active = mutableSetOf<Call>()
    private var retired = false
    private var drained: (() -> Unit)? = null

    override fun newCall(request: Request): Call = client.newCall(request).also {
        SonyHlsRace.current.get()?.attach(it)
    }

    override fun callStart(call: Call) {
        // A loader can start a retry or a fallback after the switch, even for a call
        // constructed before retire(). Register and check retirement under the same lock.
        val cancel = synchronized(active) {
            if (!retired) {
                active.add(call)
                if (active.size == 1) overlap?.newBusy()
            }
            retired
        }
        if (cancel) call.cancel()
    }

    override fun callEnd(call: Call) = finish(call)
    override fun callFailed(call: Call, ioe: IOException) = finish(call)

    private fun finish(call: Call) {
        val notify = synchronized(active) {
            if (!active.remove(call) || active.isNotEmpty()) return
            overlap?.newIdle()
            drained.also { drained = null }
        }
        notify?.invoke()
    }

    fun retire(onDrained: (Int) -> Unit) {
        val calls = synchronized(active) {
            if (retired) return
            retired = true
            val count = active.size
            if (count > 0) drained = { onDrained(count) }
            active.toList()
        }
        if (calls.isEmpty()) {
            onDrained(0)
        } else {
            // Closing a socket must never block the remote or the next channel's prefetch.
            cancellations.execute { calls.forEach { it.cancel() } }
        }
    }
}
