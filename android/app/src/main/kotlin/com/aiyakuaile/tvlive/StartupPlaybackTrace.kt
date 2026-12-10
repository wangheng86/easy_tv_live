package com.aiyakuaile.tvlive

import android.os.SystemClock
import android.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener

@UnstableApi
internal class StartupPlaybackTrace(
    private val request: Int,
    private val tuneAt: Long,
) : TransferListener {
    private data class Transfer(val id: Int, val kind: String, var bytes: Long = 0)

    private val transfers = mutableMapOf<DataSource, Transfer>()
    private var nextId = 0
    private var finished = false

    @Synchronized
    override fun onTransferInitializing(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
        if (!isNetwork || finished || nextId >= 12) return
        val path = dataSpec.uri.path.orEmpty()
        val kind = if (path.endsWith(".m3u8", ignoreCase = true)) "manifest" else "media"
        val transfer = Transfer(++nextId, kind)
        transfers[source] = transfer
        logTransfer("open", transfer)
    }

    @Synchronized
    override fun onTransferStart(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
        transfers[source]?.let { logTransfer("response", it) }
    }

    @Synchronized
    override fun onBytesTransferred(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean, bytesTransferred: Int) {
        val transfer = transfers[source] ?: return
        val first = transfer.bytes == 0L
        transfer.bytes += bytesTransferred
        if (first) logTransfer("first_bytes", transfer)
    }

    @Synchronized
    override fun onTransferEnd(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
        transfers.remove(source)?.let { logTransfer("end", it) }
    }

    @Synchronized
    fun mark(stage: String, time: Long) {
        if (!finished) Log.i("TV_PERF", "startup_trace request=$request stage=$stage ms=${time - tuneAt}")
    }

    @Synchronized
    fun finish() {
        finished = true
        transfers.clear()
    }

    private fun logTransfer(stage: String, transfer: Transfer) {
        val elapsed = SystemClock.elapsedRealtime() - tuneAt
        Log.i("TV_PERF", "startup_trace request=$request stage=$stage ms=$elapsed " +
            "transfer=${transfer.id} kind=${transfer.kind} bytes=${transfer.bytes}")
    }
}
