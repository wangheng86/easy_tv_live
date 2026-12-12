package com.aiyakuaile.tvlive

import android.os.Build
import android.view.SurfaceControl
import android.view.SurfaceView
import java.util.concurrent.Executor

/** Join the matching Media3 event and a BLAST buffer commit. Only the UI thread swaps layers. */
internal class VideoHandoff(private val ui: Executor) {
    private inner class Ticket(val item: String, val view: SurfaceView, val idlePlane: Boolean) {
        private var armed = false
        var committed = false
        var publish: (() -> Unit)? = null

        @Synchronized fun markNextBuffer() {
            if (armed || pending !== this || Build.VERSION.SDK_INT < 34) return
            SurfaceControl.Transaction().use { marker ->
                marker.addTransactionCommittedListener(ui) {
                    if (pending === this) {
                        committed = true
                        finish(this)
                    }
                }
                try {
                    view.applyTransactionToFrame(marker)
                    armed = true
                } catch (_: IllegalStateException) {
                    // The holder was destroyed; a later valid output gets its own first-frame event.
                }
            }
        }
    }

    @Volatile private var pending: Ticket? = null

    fun expect(item: String, view: SurfaceView, idlePlane: Boolean) {
        pending = Ticket(item, view, idlePlane)
    }

    fun clear() { pending = null }

    /** Playback thread, immediately before submitting this stream's first output to the codec surface. */
    fun beforeFirstRelease(item: String) {
        pending?.takeIf { it.item == item && it.idlePlane }?.markNextBuffer()
    }

    fun firstFrame(item: String?, view: SurfaceView?, publish: () -> Unit) {
        val ticket = pending ?: return
        if (ticket.item != item || ticket.view !== view) return
        ticket.publish = publish
        // An interrupted tune may have queued buffers on this plane. In that case mark a buffer
        // after the matching render event so an abandoned stream can never make the plane visible.
        ticket.markNextBuffer()
        finish(ticket)
    }

    private fun finish(ticket: Ticket) {
        val action = ticket.publish ?: return
        if (!ticket.committed || pending !== ticket) return
        pending = null
        action()
    }
}
