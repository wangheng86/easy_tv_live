package com.aiyakuaile.tvlive

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.PixelCopy
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.widget.FrameLayout
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData
import androidx.media3.exoplayer.upstream.DefaultAllocator
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import io.flutter.plugin.common.StandardMessageCodec
import kotlin.math.abs

@UnstableApi
internal class SonyTvPlayback(context: Context, messenger: BinaryMessenger, private val launchCache: SonyLiveLaunchCache?) {
    private companion object {
        const val BUFFER_TARGET_BYTES = 96 * 1024 * 1024
        const val BACKGROUND_RELEASE_MS = 10_000L
    }

    private data class Source(
        val id: Int,
        val uri: String,
        val userAgent: String?,
        val catchup: Boolean,
        val serial: Int? = null,
        val aspectRatio: Double? = null,
    )

    private val appContext = context.applicationContext
    private val videoCodecPreparation =
        if (Build.VERSION.SDK_INT in 29..30) SonyVideoCodecPreparation(appContext) else null
    private var videoSampleMime: String? = null
    private val channel = MethodChannel(messenger, "easyiptv/sony-tv-player")
    private val handler = Handler(Looper.getMainLooper())
    private var player: ExoPlayer? = null
    private var surfaceHost: FrameLayout? = null
    private var surface: SurfaceView? = null
    private var playerSurface: SurfaceView? = null
    private var outputUsed = false
    private var mediaSources: DefaultMediaSourceFactory? = null
    private var mediaSourceUserAgent: String? = null
    private var immediateHls: SonyImmediateHls? = null
    private var request = -1
    private var mediaId: String? = null
    private var preloading: Source? = null
    private val expirePreload = Runnable { if (preloading != null) stop() }
    private var submittedAt = 0L
    private var sourceSetAt = 0L
    private var readyAt: Long? = null
    private var loadStartedAt: Long? = null
    private var decoderInitAt: Long? = null
    private var frameRendered = false
    private var framePresented = false
    private var pendingPresentation: Runnable? = null
    private var reportedVideoSize = VideoSize.UNKNOWN
    private var playerReused = false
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
    private var traceNextStartup = false
    private var startupTrace: StartupPlaybackTrace? = null
    private var usingStartupHint = false

    private fun resetPresentation() {
        pendingPresentation?.let(handler::removeCallbacks)
        pendingPresentation = null
        framePresented = false
    }

    private fun verifySurfaceFrame(output: Surface, onConfirmed: () -> Unit) {
        val bitmap = Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888)
        val check = object : Runnable {
            private var attempts = 0
            private var inFlight = false

            private fun complete(result: Int) {
                inFlight = false
                if (pendingPresentation !== this) return
                if (result == PixelCopy.SUCCESS) {
                    pendingPresentation = null
                    framePresented = true
                    Log.i("TV_PERF", "surface_frame_confirmed request=$request attempts=$attempts")
                    onConfirmed()
                } else if (attempts >= 32 && !inBackground) {
                    pendingPresentation = null
                    sendState(surfaceError = "SURFACE_FRAME_UNAVAILABLE")
                } else if (!inBackground) {
                    handler.postDelayed(this, 24)
                }
            }

            override fun run() {
                if (pendingPresentation !== this || inBackground || inFlight) return
                attempts++
                if (!output.isValid) {
                    complete(PixelCopy.ERROR_SOURCE_INVALID)
                    return
                }
                try {
                    inFlight = true
                    PixelCopy.request(output, bitmap, { result -> complete(result) }, handler)
                } catch (_: IllegalArgumentException) {
                    complete(PixelCopy.ERROR_SOURCE_INVALID)
                }
            }
        }
        pendingPresentation = check
        check.run()
    }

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
            val host = FrameLayout(context)
            surfaceHost = host
            outputUsed = false
            createOutput(host)
            return object : PlatformView {
                override fun getView() = host

                override fun dispose() {
                    if (surfaceHost === host) {
                        resetPresentation()
                        playerSurface?.let { player?.clearVideoSurfaceView(it) }
                        playerSurface = null
                        surface = null
                        surfaceHost = null
                    }
                }
            }
        }
    }

    private fun createOutput(host: FrameLayout) {
        // Keep the bound output until the new holder is valid, so the codec can
        // switch directly between surfaces without an intermediate null output.
        surface?.takeIf { it !== playerSurface }?.let(host::removeView)
        val view = SurfaceView(host.context)
        surface = view
        view.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                if (surface === view) {
                    videoCodecPreparation?.prepareSurface(holder.surface)
                    attachOutput()
                }
            }
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit
            override fun surfaceDestroyed(holder: SurfaceHolder) = Unit
        })
        view.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
            if (surface === view && frameRendered) sendState()
        }
        host.addView(view, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT,
        ))
    }

    private fun attachOutput() {
        val active = player ?: return
        val view = surface ?: return
        if (preloading != null || view === playerSurface || !view.holder.surface.isValid) return
        val previous = playerSurface
        playerSurface = view
        active.setVideoSurfaceView(view)
        previous?.let { surfaceHost?.removeView(it) }
        outputUsed = true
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
                    traceNextStartup = call.argument<Boolean>("traceStartup") == true
                    val next = Source(
                        id, uri, call.argument("userAgent"), call.argument<Boolean>("catchup") == true,
                        call.argument<Number>("channelSerial")?.toInt(),
                        call.argument<Number>("aspectRatio")?.toDouble(),
                    )
                    val staged = preloading
                    val firstTune = request < 0
                    if (staged != null && adoptPreload(staged, next)) {
                        result.success(null)
                        return
                    }
                    if (staged != null) stop()
                    source = next
                    wantsPlayback = true
                    savedPosition = 0L
                    if (!inBackground) {
                        val hint = if (firstTune && !next.catchup) {
                            launchCache?.hint(uri) ?: SonyHlsStartupHint.match(
                                Uri.parse(uri), call.argument("hlsStartupSource"), call.argument("hlsStartupCodecs"),
                            )
                        } else null
                        tune(next, hint = hint)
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
            "setAspectRatio" -> {
                if (call.argument<Number>("request")?.toInt() == request) {
                    source = source?.copy(aspectRatio = call.argument<Number>("aspectRatio")?.toDouble())
                    sendState()
                }
                result.success(null)
            }
            "seekTo" -> {
                val active = player
                val id = call.argument<Number>("request")?.toInt()
                val position = call.argument<Number>("positionMs")?.toLong()
                if (!inBackground && catchup && id == request && position != null &&
                    active?.currentMediaItem?.mediaId == mediaId && active != null &&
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

    private fun tune(
        next: Source,
        resume: Boolean = false,
        retry: Boolean = false,
        hint: SonyHlsStartupHint? = null,
    ) {
        finishRebuffer("tune")
        if (!retry) submittedAt = SystemClock.elapsedRealtime()
        request = next.id
        startupTrace?.finish()
        startupTrace = if (traceNextStartup && !resume && player == null) {
            StartupPlaybackTrace(request, submittedAt)
        } else null
        val previousHls = immediateHls
        val uri = Uri.parse(next.uri)
        immediateHls = if (player != null && !resume && !retry && !next.catchup &&
            hint == null && uri.path.orEmpty().endsWith(".m3u8", ignoreCase = true) &&
            videoCodecPreparation?.recognizes(next.uri) == true
        ) {
            SonyImmediateHls(uri, upstream(next.userAgent), next.id)
        } else null
        previousHls?.discard()
        readyAt = null
        loadStartedAt = null
        decoderInitAt = null
        frameRendered = false
        resetPresentation()
        reportedVideoSize = VideoSize.UNKNOWN
        catchup = next.catchup
        resumedSource = resume
        handler.removeCallbacks(updatePosition)
        handler.removeCallbacks(sampleBuffer)
        playerReused = player != null

        videoCodecPreparation?.clear()
        videoCodecPreparation?.identify(next.uri.takeUnless { next.catchup })
        if (!resume && !retry && !next.catchup) {
            videoSampleMime?.let { videoCodecPreparation?.prepare(next.id, next.uri, it) }
        }
        val active = player ?: createPlayer().also { player = it }
        val itemId = if (preloading != null) "live-launch" else next.id.toString()
        mediaId = itemId
        val item = MediaItem.Builder().setMediaId(itemId).setUri(next.uri).build()
        usingStartupHint = hint != null
        val prefetched = immediateHls
        val factory = when {
            hint != null -> HlsMediaSource.Factory(upstream(next.userAgent)).setPlaylistParserFactory(hint)
            prefetched != null -> HlsMediaSource.Factory(prefetched)
            else -> mediaSourceFactory(next.userAgent)
        }
        val media = factory.createMediaSource(item)
        if (resume && catchup) {
            active.setMediaSource(media, savedPosition)
        } else {
            active.setMediaSource(media)
        }
        sourceSetAt = SystemClock.elapsedRealtime()
        if (outputUsed) surfaceHost?.let(::createOutput)
        attachOutput()
        active.prepare()
        active.playWhenReady = wantsPlayback
    }

    private fun mediaSourceFactory(userAgent: String?): DefaultMediaSourceFactory {
        val agent = userAgent?.takeIf { it.isNotBlank() } ?: "ExoPlayer"
        val trace = startupTrace
        val existing = mediaSources
        if (trace == null && existing != null && mediaSourceUserAgent == agent) return existing
        val upstream = upstream(agent)
        if (trace != null) return DefaultMediaSourceFactory(upstream)
        return DefaultMediaSourceFactory(upstream).also {
            mediaSources = it
            mediaSourceUserAgent = agent
        }
    }

    private fun upstream(userAgent: String?): DefaultDataSource.Factory {
        val agent = userAgent?.takeIf { it.isNotBlank() } ?: "ExoPlayer"
        val trace = startupTrace
        val http = DefaultHttpDataSource.Factory()
            .setUserAgent(agent)
            .setAllowCrossProtocolRedirects(true)
        if (trace != null) http.setTransferListener(trace)
        return DefaultDataSource.Factory(appContext, http)
    }

    private fun createPlayer(): ExoPlayer {
        val renderers = object : DefaultRenderersFactory(appContext) {
            override fun getCodecAdapterFactory() =
                videoCodecPreparation ?: super.getCodecAdapterFactory()
        }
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
            addListener(object : Player.Listener {
                override fun onEvents(player: Player, events: Player.Events) {
                    if (mediaId == null || player.currentMediaItem?.mediaId != mediaId) return
                    if (preloading != null && events.contains(Player.EVENT_PLAYER_ERROR)) {
                        handler.post { if (preloading != null && player.playerError != null) stop() }
                        return
                    }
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
                    if (events.contains(Player.EVENT_PLAYER_ERROR) && usingStartupHint && !frameRendered &&
                        !inBackground
                    ) {
                        source?.let { failed ->
                            usingStartupHint = false
                            handler.post {
                                if (source === failed && !inBackground && !frameRendered) {
                                    Log.i("TV_PERF", "startup_hls_hint_retry request=$request")
                                    tune(failed, retry = true)
                                }
                            }
                        }
                        return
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
                    if (isCurrent(eventTime)) {
                        decoderInitAt = initializedTimestampMs
                        startupTrace?.mark("decoder_start", initializedTimestampMs - initializationDurationMs)
                        startupTrace?.mark("decoder_ready", initializedTimestampMs)
                    }
                }

                override fun onVideoInputFormatChanged(
                    eventTime: AnalyticsListener.EventTime,
                    format: Format,
                    decoderReuseEvaluation: DecoderReuseEvaluation?,
                ) {
                    if (isCurrent(eventTime)) {
                        videoSampleMime = format.sampleMimeType
                        startupTrace?.mark("video_format", eventTime.realtimeMs)
                    }
                }

                override fun onVideoSizeChanged(eventTime: AnalyticsListener.EventTime, size: VideoSize) {
                    if (!isCurrent(eventTime) || size == reportedVideoSize) return
                    reportedVideoSize = size
                    sendState()
                }

                override fun onRenderedFirstFrame(
                    eventTime: AnalyticsListener.EventTime,
                    output: Any,
                    renderTimeMs: Long,
                ) {
                    if (frameRendered || renderTimeMs < sourceSetAt || !isCurrent(eventTime) ||
                        output !is Surface || output != surface?.holder?.surface
                    ) return
                    frameRendered = true
                    videoCodecPreparation?.clear()
                    if (reportedVideoSize == VideoSize.UNKNOWN) {
                        reportedVideoSize = player?.videoSize ?: VideoSize.UNKNOWN
                    }
                    usingStartupHint = false
                    val firstFrameAt = renderTimeMs
                    startupTrace?.mark("first_frame", firstFrameAt)
                    startupTrace?.finish()
                    startupTrace = null
                    if (!resumedSource && !catchup) {
                        source?.let { launchCache?.remember(it.serial, it.uri, it.userAgent) }
                    }
                    if (launchCache != null) {
                        Log.i("TV_PERF", "startup_render_delay ms=${SystemClock.elapsedRealtime() - firstFrameAt}")
                    }
                    val ready = readyAt
                    if (resumedSource) {
                        Log.i("TV_PERF", "resume_first_frame request=$request ms=${firstFrameAt - submittedAt} " +
                            "catchup=$catchup positionMs=$currentPosition")
                    }
                    if (sampleBuffers) handler.post(sampleBuffer)
                    verifySurfaceFrame(output) {
                        channel.invokeMethod(
                            "firstFrame",
                            mapOf(
                                "request" to request,
                                "sourceSetMs" to sourceSetAt - submittedAt,
                                "readyMs" to ready?.let { it - sourceSetAt },
                                "firstLoadMs" to loadStartedAt?.let { (it - submittedAt).coerceAtLeast(0) },
                                "decoderInitMs" to decoderInitAt?.let { (it - submittedAt).coerceAtLeast(0) },
                                "firstFrameMs" to firstFrameAt - submittedAt,
                                "frameDispatchMs" to SystemClock.elapsedRealtime() - firstFrameAt,
                                "reusedPlayer" to playerReused,
                                "reusedSurface" to false,
                            ),
                        )
                        sendState()
                    }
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
        if (mediaId == null || eventTime.timeline.isEmpty ||
            eventTime.windowIndex !in 0 until eventTime.timeline.windowCount
        ) return false
        return eventTime.timeline.getWindow(eventTime.windowIndex, Timeline.Window())
            .mediaItem.mediaId == mediaId
    }

    private fun tracksPosition() = request >= 0 && catchup && !inBackground && player?.isPlaying == true

    private fun schedulePosition() {
        handler.removeCallbacks(updatePosition)
        if (tracksPosition()) handler.postDelayed(updatePosition, 500)
    }

    private fun sendState(surfaceError: String? = null) {
        val active = player ?: return
        if (request < 0) return
        val error: PlaybackException? = active.playerError
        val size = reportedVideoSize
        val displayWidth = size.width * size.pixelWidthHeightRatio
        val aspectRatio = source?.aspectRatio
        val surfaceReady = surface?.let { view ->
            if (displayWidth <= 0 || size.height <= 0 || view.width <= 0 || view.height <= 0) {
                false
            } else {
                val ratio = aspectRatio ?: displayWidth.toDouble() / size.height
                // Flutter's fitted bounds can differ by one physical pixel due to rounding.
                abs(view.width - view.height * ratio) <= maxOf(1.0, ratio)
            }
        } ?: false
        channel.invokeMethod(
            "state",
            mapOf(
                "request" to request,
                "initialized" to (framePresented && surfaceReady),
                "playing" to active.isPlaying,
                "buffering" to (active.playbackState == Player.STATE_BUFFERING),
                "completed" to (active.playbackState == Player.STATE_ENDED),
                "positionMs" to if (catchup) active.currentPosition else 0,
                "durationMs" to if (catchup) active.duration.coerceAtLeast(0L) else 0L,
                "seekable" to (catchup && active.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)),
                "width" to displayWidth,
                "height" to size.height,
                "aspectRatio" to aspectRatio,
                "error" to (surfaceError ?: error?.errorCodeName),
            ),
        )
    }

    fun prepareLastLiveSource() {
        val cached = launchCache?.read() ?: return
        val hint = launchCache.hint(cached.uri) ?: return
        val staged = Source(-1, cached.uri, cached.userAgent, false, cached.serial)
        preloading = staged
        wantsPlayback = false
        try {
            tune(staged, hint = hint)
            Log.i("TV_PERF", "startup_parallel_prepare")
            handler.postDelayed(expirePreload, 1500)
        } catch (_: Exception) {
            stop()
        }
    }

    private fun adoptPreload(staged: Source, next: Source): Boolean {
        val active = player ?: return false
        if (inBackground || next.catchup || defaultBufferForBenchmark || active.playerError != null ||
            staged.uri != next.uri || staged.userAgent != next.userAgent || staged.serial != next.serial
        ) return false
        preloading = null
        handler.removeCallbacks(expirePreload)
        source = next
        request = next.id
        wantsPlayback = true
        attachOutput()
        active.play()
        Log.i("TV_PERF", "startup_parallel_adopt")
        sendState()
        return true
    }

    private fun stop() {
        preloading = null
        handler.removeCallbacks(expirePreload)
        finishRebuffer("stop")
        source = null
        usingStartupHint = false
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
        videoCodecPreparation?.clear()
        immediateHls?.discard()
        immediateHls = null
        if (preloading != null) stop()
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
        if (active == null || active.currentMediaItem?.mediaId != mediaId) {
            tune(previous, resume = true)
        } else {
            active.playWhenReady = wantsPlayback
            pendingPresentation?.let {
                handler.removeCallbacks(it)
                handler.post(it)
            }
            if (sampleBuffers && frameRendered) handler.post(sampleBuffer)
        }
    }

    private fun releasePlayer() {
        videoCodecPreparation?.clear()
        videoCodecPreparation?.identify(null)
        videoSampleMime = null
        immediateHls?.discard()
        immediateHls = null
        startupTrace?.finish()
        startupTrace = null
        val active = player
        player = null
        mediaId = null
        active?.release()
        allocator = null
        playerSurface?.takeIf { it !== surface }?.let { surfaceHost?.removeView(it) }
        playerSurface = null
        frameRendered = false
        resetPresentation()
        reportedVideoSize = VideoSize.UNKNOWN
    }

    fun dispose() {
        stop()
        videoCodecPreparation?.dispose()
        surface = null
        surfaceHost = null
        channel.setMethodCallHandler(null)
    }
}
