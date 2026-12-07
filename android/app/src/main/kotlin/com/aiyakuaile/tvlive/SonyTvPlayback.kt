package com.aiyakuaile.tvlive

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.SurfaceView
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData
import androidx.media3.exoplayer.upstream.DefaultAllocator
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import io.flutter.plugin.common.StandardMessageCodec

@UnstableApi
internal class SonyTvPlayback(context: Context, messenger: BinaryMessenger) {
    private companion object {
        const val BUFFER_TARGET_BYTES = 96 * 1024 * 1024
        const val BACKGROUND_RELEASE_MS = 10_000L
    }

    private data class Source(val id: Int, val uri: String, val userAgent: String?, val catchup: Boolean)

    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, "easyiptv/sony-tv-player")
    private val handler = Handler(Looper.getMainLooper())
    private var player: ExoPlayer? = null
    private var surface: SurfaceView? = null
    private var mediaSources: DefaultMediaSourceFactory? = null
    private var mediaSourceUserAgent: String? = null
    private var request = -1
    private var submittedAt = 0L
    private var sourceSetAt = 0L
    private var readyAt: Long? = null
    private var loadStartedAt: Long? = null
    private var decoderInitAt: Long? = null
    private var lastRenderedOutput: Any? = null
    private var frameRendered = false
    private var playerReused = false
    private var surfaceReused = false
    private var catchup = false
    private var source: Source? = null
    private var inBackground = false
    private var wantsPlayback = true
    private var savedPosition = 0L
    private var resumedSource = false
    private var defaultBufferForBenchmark = false
    private var sampleBuffers = false
    private var allocator: DefaultAllocator? = null
    private var rebufferAt: Long? = null

    private val releaseInBackground = Runnable {
        if (inBackground && player != null) {
            releasePlayer()
            Log.i("TV_PERF", "background_release request=$request positionMs=$savedPosition")
        }
    }

    private val sampleBuffer = object : Runnable {
        override fun run() {
            val active = player ?: return
            if (inBackground || !frameRendered) return
            Log.i("TV_PERF", "buffer_sample request=$request bytes=${allocator?.totalBytesAllocated} " +
                "bufferedMs=${active.totalBufferedDuration} state=${active.playbackState}")
            handler.postDelayed(this, 10_000)
        }
    }

    val viewFactory = object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
        override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
            val view = SurfaceView(context)
            surface = view
            player?.setVideoSurfaceView(view)
            return object : PlatformView {
                override fun getView() = view

                override fun dispose() {
                    if (surface === view) {
                        player?.clearVideoSurfaceView(view)
                        surface = null
                    }
                }
            }
        }
    }

    private val updatePosition = object : Runnable {
        override fun run() {
            if (!tracksPosition()) return
            sendState()
            handler.postDelayed(this, 500)
        }
    }

    init {
        channel.setMethodCallHandler(::handleCall)
    }

    private fun handleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "tune" -> {
                val id = call.argument<Number>("request")?.toInt()
                val uri = call.argument<String>("uri")
                if (id == null || uri.isNullOrEmpty()) {
                    result.error("invalid_source", "Missing request or URI", null)
                    return
                }
                try {
                    defaultBufferForBenchmark = call.argument<Boolean>("defaultBufferForBenchmark") == true
                    sampleBuffers = call.argument<Boolean>("sampleBuffers") == true
                    val next = Source(id, uri, call.argument("userAgent"), call.argument<Boolean>("catchup") == true)
                    source = next
                    wantsPlayback = true
                    savedPosition = 0L
                    if (!inBackground) {
                        tune(next)
                    } else {
                        request = next.id
                    }
                    result.success(null)
                } catch (error: Exception) {
                    result.error("media3_source", error.message, null)
                }
            }
            "pause" -> {
                wantsPlayback = false
                finishRebuffer("pause")
                if (!inBackground) player?.pause()
                result.success(null)
            }
            "play" -> {
                wantsPlayback = true
                if (!inBackground) player?.play()
                result.success(null)
            }
            "seekTo" -> {
                val active = player
                val id = call.argument<Number>("request")?.toInt()
                val position = call.argument<Number>("positionMs")?.toLong()
                if (!inBackground && catchup && id == request && position != null &&
                    active?.currentMediaItem?.mediaId == request.toString() &&
                    active.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM) &&
                    active.duration > 0
                ) {
                    active.seekTo(position.coerceIn(0L, active.duration))
                    sendState()
                }
                result.success(null)
            }
            "stop" -> {
                stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun tune(next: Source, resume: Boolean = false) {
        finishRebuffer("tune")
        submittedAt = SystemClock.elapsedRealtime()
        request = next.id
        readyAt = null
        loadStartedAt = null
        decoderInitAt = null
        frameRendered = false
        catchup = next.catchup
        resumedSource = resume
        handler.removeCallbacks(updatePosition)
        handler.removeCallbacks(sampleBuffer)
        playerReused = player != null
        surfaceReused = playerReused && lastRenderedOutput != null &&
            lastRenderedOutput == surface?.holder?.surface

        val active = player ?: createPlayer().also { player = it }
        val item = MediaItem.Builder().setMediaId(next.id.toString()).setUri(next.uri).build()
        val media = mediaSourceFactory(next.userAgent).createMediaSource(item)
        if (resume && catchup) {
            active.setMediaSource(media, savedPosition)
        } else {
            active.setMediaSource(media)
        }
        sourceSetAt = SystemClock.elapsedRealtime()
        active.prepare()
        active.playWhenReady = wantsPlayback
    }

    private fun mediaSourceFactory(userAgent: String?): DefaultMediaSourceFactory {
        val agent = userAgent?.takeIf { it.isNotBlank() } ?: "ExoPlayer"
        val existing = mediaSources
        if (existing != null && mediaSourceUserAgent == agent) return existing
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent(agent)
            .setAllowCrossProtocolRedirects(true)
        val upstream = DefaultDataSource.Factory(appContext, http)
        return DefaultMediaSourceFactory(upstream).also {
            mediaSources = it
            mediaSourceUserAgent = agent
        }
    }

    private fun createPlayer(): ExoPlayer {
        val renderers = DefaultRenderersFactory(appContext)
            .experimentalSetEnableMediaCodecVideoRendererPrewarming(false)
        val buffers = DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        allocator = buffers
        val loadControl = DefaultLoadControl.Builder().setAllocator(buffers)
        if (!defaultBufferForBenchmark) loadControl.setTargetBufferBytes(BUFFER_TARGET_BYTES)
        Log.i("TV_PERF", "buffer_target bytes=${if (defaultBufferForBenchmark) "auto" else BUFFER_TARGET_BYTES}")
        return ExoPlayer.Builder(appContext, renderers).setLoadControl(loadControl.build()).build().apply {
            setAudioAttributes(
                AudioAttributes.Builder().setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),
                true,
            )
            surface?.let(::setVideoSurfaceView)
            addListener(object : Player.Listener {
                override fun onEvents(player: Player, events: Player.Events) {
                    if (request < 0 || player.currentMediaItem?.mediaId != request.toString()) return
                    if (events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED)) {
                        if (player.playbackState == Player.STATE_READY && readyAt == null) {
                            readyAt = SystemClock.elapsedRealtime()
                        }
                        if (frameRendered && !inBackground && player.playWhenReady &&
                            player.playbackState == Player.STATE_BUFFERING
                        ) {
                            if (rebufferAt == null) {
                                rebufferAt = SystemClock.elapsedRealtime()
                                Log.i("TV_PERF", "rebuffer_start request=$request bytes=${allocator?.totalBytesAllocated}")
                            }
                        } else {
                            finishRebuffer(if (player.playbackState == Player.STATE_READY) "ready" else "state")
                        }
                    }
                    if (events.contains(Player.EVENT_PLAYER_ERROR) ||
                        (catchup && (events.contains(Player.EVENT_TIMELINE_CHANGED) ||
                            events.contains(Player.EVENT_POSITION_DISCONTINUITY))) ||
                        events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED) ||
                        events.contains(Player.EVENT_IS_PLAYING_CHANGED) ||
                        events.contains(Player.EVENT_VIDEO_SIZE_CHANGED)
                    ) {
                        sendState()
                        schedulePosition()
                    }
                }
            })
            addAnalyticsListener(object : AnalyticsListener {
                override fun onLoadStarted(
                    eventTime: AnalyticsListener.EventTime,
                    loadEventInfo: LoadEventInfo,
                    mediaLoadData: MediaLoadData,
                    retryCount: Int,
                ) {
                    if (loadStartedAt == null && isCurrent(eventTime)) {
                        loadStartedAt = loadEventInfo.elapsedRealtimeMs
                    }
                }

                override fun onVideoDecoderInitialized(
                    eventTime: AnalyticsListener.EventTime,
                    decoderName: String,
                    initializedTimestampMs: Long,
                    initializationDurationMs: Long,
                ) {
                    if (isCurrent(eventTime)) decoderInitAt = initializedTimestampMs
                }

                override fun onRenderedFirstFrame(
                    eventTime: AnalyticsListener.EventTime,
                    output: Any,
                    renderTimeMs: Long,
                ) {
                    if (frameRendered || !isCurrent(eventTime) || output != surface?.holder?.surface) return
                    frameRendered = true
                    lastRenderedOutput = output
                    val firstFrameAt = renderTimeMs.coerceAtLeast(submittedAt)
                    val ready = readyAt
                    if (resumedSource) {
                        Log.i("TV_PERF", "resume_first_frame request=$request ms=${firstFrameAt - submittedAt} " +
                            "catchup=$catchup positionMs=$currentPosition")
                    }
                    if (sampleBuffers) handler.post(sampleBuffer)
                    channel.invokeMethod(
                        "firstFrame",
                        mapOf(
                            "request" to request,
                            "sourceSetMs" to sourceSetAt - submittedAt,
                            "readyMs" to ready?.let { it - sourceSetAt },
                            "firstLoadMs" to loadStartedAt?.let { (it - submittedAt).coerceAtLeast(0) },
                            "decoderInitMs" to decoderInitAt?.let { (it - submittedAt).coerceAtLeast(0) },
                            "firstFrameMs" to firstFrameAt - submittedAt,
                            "reusedPlayer" to playerReused,
                            "reusedSurface" to surfaceReused,
                        ),
                    )
                    sendState()
                }
            })
        }
    }

    private fun finishRebuffer(reason: String) {
        val started = rebufferAt ?: return
        Log.i("TV_PERF", "rebuffer_end request=$request ms=${SystemClock.elapsedRealtime() - started} reason=$reason")
        rebufferAt = null
    }

    private fun isCurrent(eventTime: AnalyticsListener.EventTime): Boolean {
        if (request < 0 || eventTime.timeline.isEmpty ||
            eventTime.windowIndex !in 0 until eventTime.timeline.windowCount
        ) return false
        return eventTime.timeline.getWindow(eventTime.windowIndex, Timeline.Window())
            .mediaItem.mediaId == request.toString()
    }

    private fun tracksPosition() = request >= 0 && catchup && !inBackground && player?.isPlaying == true

    private fun schedulePosition() {
        handler.removeCallbacks(updatePosition)
        if (tracksPosition()) handler.postDelayed(updatePosition, 500)
    }

    private fun sendState() {
        val active = player ?: return
        if (request < 0) return
        val error: PlaybackException? = active.playerError
        val size = active.videoSize
        channel.invokeMethod(
            "state",
            mapOf(
                "request" to request,
                "initialized" to frameRendered,
                "playing" to active.isPlaying,
                "buffering" to (active.playbackState == Player.STATE_BUFFERING),
                "completed" to (active.playbackState == Player.STATE_ENDED),
                "positionMs" to if (catchup) active.currentPosition else 0,
                "durationMs" to if (catchup) active.duration.coerceAtLeast(0L) else 0L,
                "seekable" to (catchup && active.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)),
                "width" to size.width * size.pixelWidthHeightRatio,
                "height" to size.height,
                "error" to error?.errorCodeName,
            ),
        )
    }

    private fun stop() {
        finishRebuffer("stop")
        source = null
        request = -1
        savedPosition = 0L
        handler.removeCallbacks(updatePosition)
        handler.removeCallbacks(sampleBuffer)
        handler.removeCallbacks(releaseInBackground)
        releasePlayer()
    }

    fun pauseForBackground() {
        if (inBackground) return
        inBackground = true
        finishRebuffer("background")
        handler.removeCallbacks(sampleBuffer)
        savedPosition = if (catchup) player?.currentPosition ?: 0L else 0L
        player?.pause()
        if (!defaultBufferForBenchmark && player != null) {
            handler.postDelayed(releaseInBackground, BACKGROUND_RELEASE_MS)
        }
    }

    fun restoreFromBackground() {
        if (!inBackground) return
        inBackground = false
        handler.removeCallbacks(releaseInBackground)
        val previous = source ?: return
        val active = player
        if (active == null || active.currentMediaItem?.mediaId != previous.id.toString()) {
            tune(previous, resume = true)
        } else {
            active.playWhenReady = wantsPlayback
            if (sampleBuffers && frameRendered) handler.post(sampleBuffer)
        }
    }

    private fun releasePlayer() {
        val active = player
        player = null
        active?.release()
        allocator = null
        lastRenderedOutput = null
        frameRendered = false
    }

    fun dispose() {
        stop()
        surface = null
        channel.setMethodCallHandler(null)
    }
}
