package com.aiyakuaile.tvlive

import android.os.SystemClock
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import okhttp3.Call
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/** Races are local to a single manifest or segment. Never cancel a different tune's calls. */
@UnstableApi
internal object SonyHlsRace {
    const val PREFIX = 1128
    val current = ThreadLocal<Slot>()
    private val workers = Executors.newCachedThreadPool { Thread(it, "iptv-hls-load") }
    private val timer = Executors.newSingleThreadScheduledExecutor { Thread(it, "iptv-hls-timer") }

    class Slot(val lane: Int) {
        var peers: List<Slot> = emptyList()
        val offer = CompletableFuture<(DataSource, Long, ByteArray, Slot) -> Boolean>()
        private val stopped = AtomicBoolean(false)
        private val call = AtomicReference<Call?>()

        fun attach(value: Call) {
            call.set(value)
            if (stopped.get()) value.cancel()
        }

        fun stop() {
            if (stopped.compareAndSet(false, true)) call.get()?.cancel()
        }

        fun retire(keep: Slot? = null) {
            peers.forEach { if (it !== keep) it.stop() }
            offer.complete { _, _, _, _ -> false }
        }
    }

    // Two immediate requests plus one delayed attempt for the startup manifests only.
    fun <T : Any> manifest(load: () -> T?): T? =
        race(listOf(0L, 0L, 120L), false, { load() }, { _, _, _ -> false }, {})

    fun <T : Any> segment(
        keyMs: Long,
        plus: Boolean,
        load: (Int) -> T?,
        retain: (T, Slot, Slot) -> Boolean,
        release: (T) -> Unit,
    ): T? {
        val delays = mutableListOf(0L, 120L)
        if (plus) delays.add((keyMs + 300 - SystemClock.uptimeMillis()).coerceAtLeast(0L))
        return race(delays, plus, load, retain, release)
    }

    private fun <T : Any> race(
        delays: List<Long>,
        keepPeers: Boolean,
        load: (Int) -> T?,
        retain: (T, Slot, Slot) -> Boolean,
        release: (T) -> Unit,
    ): T? {
        val slots = delays.indices.map { Slot(it + 1) }
        if (keepPeers) slots.forEach { owner -> owner.peers = slots.filter { it !== owner } }
        val winner = CompletableFuture<Pair<Slot, T>?>()
        val remaining = AtomicInteger(slots.size)
        fun attempt(slot: Slot) {
            if (winner.isDone) return
            current.set(slot)
            try {
                val result = load(slot.lane) ?: return
                if (!winner.complete(slot to result)) {
                    val first = winner.getNow(null)?.first
                    val handedOff = keepPeers && first != null &&
                        runCatching { retain(result, slot, first) }.getOrDefault(false)
                    if (!handedOff) release(result)
                }
            } catch (_: Exception) {
                // Failed or cancelled. Another lane can still complete this request.
            } finally {
                current.remove()
                if (remaining.decrementAndGet() == 0) winner.complete(null)
            }
        }
        val tasks = delays.mapIndexed { i, delay ->
            val work = Runnable { if (!winner.isDone) workers.execute { attempt(slots[i]) } }
            if (delay == 0L) { work.run(); null } else timer.schedule(work, delay, TimeUnit.MILLISECONDS)
        }
        try {
            return winner.get()?.second
        } finally {
            tasks.forEach { it?.cancel(false) }
            winner.complete(null)
            val selected = winner.getNow(null)?.first
            if (!keepPeers || selected == null) slots.forEach { if (it !== selected) it.stop() }
        }
    }
}
