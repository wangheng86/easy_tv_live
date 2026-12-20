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
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.VideoSize
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSource
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.hls.DefaultHlsDataSourceFactory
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
internal class SonyTvPlayback(
    context: Context,
    messenger: BinaryMessenger,
    private val launchCache: SonyLiveLaunchCache?,
    private val fccEnabled: Boolean,
    private val sonyLiveClock: Boolean,
    private val measureMotion: Boolean = false,
    traceInput: Boolean = false,
    private val limitZapBuffer: Boolean = false,
) {
    private companion object {
        const val SONY_LIVE_START_MS = 500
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

    var lastZapKeyMs = 0L
    private val appContext = context.applicationContext
    private val videoCodecPreparation =
        if (Build.VERSION.SDK_INT in 29..30) SonyVideoCodecPreparation(appContext) else null
    private val handoff = if (fccEnabled && Build.VERSION.SDK_INT >= 34) VideoHandoff(appContext.mainExecutor) else null
    private val traceDir = if (traceInput && fccEnabled) appContext.getExternalFilesDir(null)?.let { java.io.File(it, "input-trace-" + System.currentTimeMillis()).also { dir -> Log.i("ZapInput","dir=" + dir.absolutePath) } } else null
    @Volatile private var inputTrace: FirstAccessTrace? = null
    private val startClock = if (fccEnabled || sonyLiveClock) {
        LiveStartClock(
            measure = measureMotion,
            hlgHint = { item -> sonyLiveClock && immediateHls?.specifiesHlg(item) == true },
            uhdLeadUs = if (fccEnabled) 55_000L else 0L,
            traceForItem = if (traceDir == null) null else { item ->
                inputTrace?.takeIf { item?.substringBefore('/') == it.id.toString() }
            },
        ) { handoff?.beforeFirstRelease(it) }
    } else null
    private val resident = if (fccEnabled) ResidentVideoCodecs(appContext, if (traceDir == null) null else { -> inputTrace }) else null
    private var immediateTs: ImmediateLiveTs? = null
    private val liveOutputs = ArrayList<SurfaceView>(2)
    private var visibleOutput: SurfaceView? = null
    private var badge: ChannelBadge? = null
    private var previewSerial: Int? = null
    private var badgeRequest: Int? = null
    private var selectionRevision = 0L
    private var streamRevision = 0L
    private var channelKeysEnabled = false

    private var tuneGeneration = 0L
    private var liveSwitch = false
    private var retryingResident = false
    private var pendingRecovery = false
    private var videoSampleMime: String? = null
    private val liveFormats = object : LinkedHashMap<String, String>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?) = size > 96
    }
    private val channel = MethodChannel(messenger, "easyiptv/sony-tv-player")
    private val handler = Handler(Looper.getMainLooper())
    private var player: ExoPlayer? = null
    private var surfaceHost: FrameLayout? = null
    private var surface: SurfaceView? = null
    private var playerSurface: SurfaceView? = null
    private var outputUsed = false
    private var mediaSources: DefaultMediaSourceFactory? = null
    private var mediaSourceUserAgent: String? = null
    @Volatile private var immediateHls: SonyImmediateHls? = null
    private var liveHttp: SonyLiveHttp? = null
    private var liveTrace: SonyLiveTrace? = null
    @Volatile private var zapBuffer: SonyZapBuffer? = null
    @Volatile private var request = -1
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
    @Volatile private var catchup = false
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
        zapBuffer = null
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
            resident?.clear()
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
            if (fccEnabled) {
                repeat(2) { liveOutputs.add(createOutput(host)) }
                surface = liveOutputs.first()
                badge = ChannelBadge(host)
            } else createOutput(host)
            return object : PlatformView {
                override fun getView() = host

                override fun dispose() {
                    if (surfaceHost === host) {
                        handoff?.clear()
                        selectionRevision++
                        badge?.clearBadge()
                        badge = null
                        resetPresentation()
                        playerSurface?.let { player?.clearVideoSurfaceView(it) }
                        playerSurface = null
                        surface = null
                        surfaceHost = null
                        visibleOutput = null
                        liveOutputs.clear()
                    }
                }
            }
        }
    }

    private fun createOutput(host: FrameLayout): SurfaceView {
        // Keep the bound output until the new holder is valid, so the codec can
        // switch directly between surfaces without an intermediate null output.
        if (!fccEnabled) surface?.takeIf { it !== playerSurface }?.let(host::removeView)
        val view = SurfaceView(host.context)
        surface = view
        view.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                if (fccEnabled) presentLayers(visibleOutput ?: surface)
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
        return view
    }

    private fun presentLayers(front: SurfaceView?, traceRequest: Int? = null) {
        if (Build.VERSION.SDK_INT < 29) return
        android.view.SurfaceControl.Transaction().use { tx ->
            if (Build.VERSION.SDK_INT >= 33 && traceRequest != null) {
                tx.addTransactionCommittedListener(Runnable::run) {
                    Log.i("ZapMotion","commit r=$traceRequest ns=${System.nanoTime()}")
                }
            }
            for (v in liveOutputs) {
                val control = v.surfaceControl ?: continue
                if (control.isValid) tx.setAlpha(control, if (v === front) 1f else 0f)
            }
            tx.apply()
        }
    }

    private fun attachOutput() {
        val active = player ?: return
        val view = surface ?: return
        if (preloading != null || view === playerSurface || !view.holder.surface.isValid) return
        val previous = playerSurface
        playerSurface = view
        active.setVideoSurfaceView(view)
        if (!fccEnabled) previous?.let { surfaceHost?.removeView(it) }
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
                    Log.e("TV_PERF","tune failed",error)
                    result.error("media3_source", error.message, null)
                }
            }
            "previewChannel" -> {
                val serial = call.argument<Number>("serial")?.toInt()
                if (fccEnabled && serial != null && !inBackground) {
                    selectionRevision++
                    previewSerial = serial
                    badgeRequest = null
                    badge?.showTarget(serial, call.argument<String>("title").orEmpty())
                    Log.i("TV_PERF","zap_preview serial=$serial t=${SystemClock.uptimeMillis()}")
                }
                result.success(null)
            }
            "channelKeys" -> {
                channelKeysEnabled = call.arguments == true
                if (!channelKeysEnabled) badge?.clearBadge()
                result.success(null)
            }
            "pause" -> {
                wantsPlayback = false
                startClock?.allowPlayback(false, player)
                finishRebuffer("pause")
                if (!inBackground) player?.pause()
                result.success(null)
            }
            "play" -> {
                wantsPlayback = true
                startClock?.allowPlayback(true, player)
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
        val overlap = retireLiveDownloads(next.id)
        request = next.id
        streamRevision = selectionRevision
        handoff?.clear()
        tuneGeneration++
        startupTrace?.finish()
        val traceColdStart = traceNextStartup && !resume && player == null
        startupTrace = if (traceColdStart || (measureMotion && next.catchup)) {
            StartupPlaybackTrace(request, submittedAt)
        } else null
        val uri = Uri.parse(next.uri)
        val ts = fccEnabled && !next.catchup && uri.scheme in listOf("http","https") &&
            Util.inferContentType(uri) == C.CONTENT_TYPE_OTHER
        val previousTs = immediateTs
        inputTrace = if (ts && next.serial in 15..16) traceDir?.let { FirstAccessTrace(next.id,it) } else null
        val early = if (ts) ImmediateLiveTs(uri,upstream(next.userAgent),next.id,inputTrace) else null
        immediateTs = early
        previousTs?.retire()
        if (!retry && !resume) {
            val preview = previewSerial
            badgeRequest = if (preview != null && !next.catchup &&
                (next.serial == null || next.serial == preview)) next.id else null
            previewSerial = null
            if (badgeRequest == null) badge?.clearBadge()
        }
        if (fccEnabled) Log.i("TV_PERF","zap_tune request=${next.id} channel=${next.serial} t=${SystemClock.elapsedRealtime()}")
        submitTune(next, resume, retry, hint, uri, ts, early, overlap)
    }

    private fun submitTune(next: Source, resume: Boolean, retry: Boolean, hint: SonyHlsStartupHint?,
                           uri: Uri, ts: Boolean, early: ImmediateLiveTs?, overlap: SonyRequestOverlap?) {
        mediaId = null
        if (ts) resident?.beginSession() else if (liveSwitch) resident?.clear()
        liveSwitch = ts
        if (!retry) retryingResident = false
        if (fccEnabled) Log.i("TV_PERF","zap_source_submit request=${next.id}")

        val isLiveHls = !next.catchup && uri.path.orEmpty().endsWith(".m3u8", ignoreCase = true)
        // A fresh factory also covers cold start, preload, resume and unknown channels.
        // A factory backed by a retired session must never enter the mediaSources cache.
        val liveUpstream = if (sonyLiveClock && isLiveHls && uri.scheme in listOf("http", "https")) {
            val trace: ((String) -> Unit)? = if (Log.isLoggable("TV_HTTP", Log.DEBUG)) {
                { line -> Log.i("TV_PERF", "live_http_phase request=${next.id} $line") }
            } else null
            val calls = SonyLiveHttp(overlap, trace)
            liveHttp = calls
            val http = OkHttpDataSource.Factory(calls)
                .setUserAgent(next.userAgent?.takeIf { it.isNotBlank() } ?: "ExoPlayer")
            startupTrace?.let { http.setTransferListener(it) }
            SonyLiveTransfers(DefaultDataSource.Factory(appContext, http), next.id)
        } else null
        immediateHls = if (player != null && !resume && !retry && isLiveHls && hint == null &&
            videoCodecPreparation?.recognizes(next.uri) == true
        ) {
            val hls = liveUpstream ?: DefaultHlsDataSourceFactory(upstream(next.userAgent))
            val route = if (sonyLiveClock) videoCodecPreparation.liveRoute(next.uri) else null
            SonyImmediateHls(uri, hls, next.id, route, lastZapKeyMs)
        } else null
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
        liveTrace = liveUpstream?.let { SonyLiveTrace(handler, active, allocator, it) }
        if (ts && liveFormats[next.uri]?.let { it != videoSampleMime } == true) {
            // A live zap discards the old GOP. Draining it to EOS delays acquisition of the new codec.
            active.stop()
        }
        val itemId = if (preloading != null) "live-launch" else if (fccEnabled) "${next.id}/$tuneGeneration" else next.id.toString()
        startClock?.target = itemId.takeIf { ts || (sonyLiveClock && !next.catchup && !defaultBufferForBenchmark) }
        startClock?.directHevcTarget = itemId.takeIf {
            sonyLiveClock && !resume && !retry && !next.catchup &&
                videoCodecPreparation?.canPrepareHevc(next.uri, videoSampleMime) == true
        }
        startClock?.catchupHandoffTarget = itemId.takeIf { handoff != null && next.catchup }
        startClock?.allowPlayback(wantsPlayback, player)
        mediaId = itemId
        val item = MediaItem.Builder().setMediaId(itemId).setUri(next.uri).build()
        usingStartupHint = hint != null
        val prefetched = immediateHls
        val factory = when {
            hint != null -> HlsMediaSource.Factory(liveUpstream ?: DefaultHlsDataSourceFactory(upstream(next.userAgent)))
                .setPlaylistParserFactory(hint)
            prefetched != null -> HlsMediaSource.Factory(prefetched)
            liveUpstream != null -> HlsMediaSource.Factory(liveUpstream)
            early != null -> {
                DefaultMediaSourceFactory(DataSource.Factory { FccTsDataSource(early.createDataSource(), next.id) })
            }
            else -> mediaSourceFactory(next.userAgent)
        }
        val media = factory.createMediaSource(item)
        if (resume && catchup) {
            active.setMediaSource(media, savedPosition)
        } else {
            active.setMediaSource(media)
        }
        sourceSetAt = SystemClock.elapsedRealtime()
        if (fccEnabled) {
            val idlePlane = surface === visibleOutput
            surface = if (visibleOutput != null) liveOutputs.firstOrNull { it !== visibleOutput } else liveOutputs.firstOrNull()
            if (visibleOutput == null) presentLayers(surface)
            else surface?.let { handoff?.expect(itemId, it, idlePlane) }
        } else if (outputUsed) surfaceHost?.let(::createOutput)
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
            override fun buildVideoRenderers(context: Context, extensionRendererMode: Int,
                mediaCodecSelector: androidx.media3.exoplayer.mediacodec.MediaCodecSelector,
                enableDecoderFallback: Boolean, eventHandler: Handler,
                eventListener: androidx.media3.exoplayer.video.VideoRendererEventListener,
                allowedVideoJoiningTimeMs: Long, out: ArrayList<androidx.media3.exoplayer.Renderer>) {
                val clock = startClock
                if (clock == null) {
                    super.buildVideoRenderers(context,extensionRendererMode,mediaCodecSelector,
                        enableDecoderFallback,eventHandler,eventListener,allowedVideoJoiningTimeMs,out)
                    return
                }
                val builder = androidx.media3.exoplayer.video.MediaCodecVideoRenderer.Builder(context)
                    .setCodecAdapterFactory(getCodecAdapterFactory()).setMediaCodecSelector(mediaCodecSelector)
                    .setEnableDecoderFallback(enableDecoderFallback).setAllowedJoiningTimeMs(allowedVideoJoiningTimeMs)
                    .setEventHandler(eventHandler).setEventListener(eventListener).setMaxDroppedFramesToNotify(50)
                out.add(clock.renderer(builder))
            }

            override fun buildAudioRenderers(
                context: Context, extensionRendererMode: Int,
                mediaCodecSelector: androidx.media3.exoplayer.mediacodec.MediaCodecSelector,
                enableDecoderFallback: Boolean, audioSink: androidx.media3.exoplayer.audio.AudioSink,
                eventHandler: Handler, eventListener: androidx.media3.exoplayer.audio.AudioRendererEventListener,
                out: ArrayList<androidx.media3.exoplayer.Renderer>,
            ) {
                if (!sonyLiveClock || videoCodecPreparation == null) {
                    super.buildAudioRenderers(context, extensionRendererMode, mediaCodecSelector,
                        enableDecoderFallback, audioSink, eventHandler, eventListener, out)
                    return
                }
                var disablingLive = false
                val factory = MediaCodecAdapter.Factory { config ->
                    val codec = videoCodecPreparation.createAdapter(config)
                    if (config.crypto == null && config.codecInfo.name == "OMX.MTK.AUDIO.DECODER.DSPMP2") {
                        SonyMp2Flush(codec, measureMotion) { disablingLive }
                    } else codec
                }
                out.add(object : androidx.media3.exoplayer.audio.MediaCodecAudioRenderer(
                    context, factory, mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, audioSink,
                ) {
                    override fun onDisabled() {
                        disablingLive = startClock?.target != null
                        try {
                            super.onDisabled()
                        } finally {
                            disablingLive = false
                        }
                    }
                })
            }

            override fun buildAudioSink(context: Context, enableFloatOutput: Boolean,
                enableAudioOutputPlaybackParams: Boolean): androidx.media3.exoplayer.audio.AudioSink? {
                startClock?.let { return it.createAudioSink(context, enableFloatOutput, enableAudioOutputPlaybackParams) }
                if (defaultBufferForBenchmark) {
                    return super.buildAudioSink(context, enableFloatOutput, enableAudioOutputPlaybackParams)
                }
                val sizes = DefaultAudioSink.AudioTrackBufferSizeProvider.DEFAULT
                return DefaultAudioSink.Builder(context)
                    .setEnableFloatOutput(enableFloatOutput)
                    .setEnableAudioOutputPlaybackParameters(enableAudioOutputPlaybackParams)
                    .setAudioTrackBufferSizeProvider { minimum, encoding, mode, frameSize, rate, bitrate, maxSpeed ->
                        // On MT5893, the default PCM buffer delays the audio clock after a live tune.
                        // Round up to whole frames, respecting the device minimum and an 83 ms floor.
                        if (!catchup && mode == DefaultAudioSink.OUTPUT_MODE_PCM && frameSize > 0) {
                            val frames = maxOf((minimum + frameSize - 1) / frameSize, rate / 12)
                            Log.i("TV_PERF", "live_pcm_buffer frames=$frames rate=$rate")
                            frames * frameSize
                        } else {
                            sizes.getBufferSizeInBytes(minimum, encoding, mode, frameSize, rate, bitrate, maxSpeed)
                        }
                    }.build()
            }

            override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory =
                if (resident != null) resident
                else videoCodecPreparation ?: super.getCodecAdapterFactory()
        }
            .experimentalSetEnableMediaCodecVideoRendererPrewarming(false)
        val buffers = DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        allocator = buffers
        val sony = !fccEnabled
        val startMs = if (sony) DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_MS else 180
        val loadPolicy = if (defaultBufferForBenchmark) {
            DefaultLoadControl.Builder().setAllocator(buffers).build()
        } else {
            object : DefaultLoadControl(
                buffers, DEFAULT_MIN_BUFFER_MS,
                if (sony) DEFAULT_MIN_BUFFER_FOR_LOCAL_PLAYBACK_MS else DEFAULT_MIN_BUFFER_MS,
                DEFAULT_MAX_BUFFER_MS, DEFAULT_MAX_BUFFER_MS, startMs, startMs,
                DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS,
                if (sony) DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_FOR_LOCAL_PLAYBACK_MS
                else DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS,
                BUFFER_TARGET_BYTES, DEFAULT_PRIORITIZE_TIME_OVER_SIZE_THRESHOLDS,
                if (sony) DEFAULT_PRIORITIZE_TIME_OVER_SIZE_THRESHOLDS_FOR_LOCAL_PLAYBACK
                else DEFAULT_PRIORITIZE_TIME_OVER_SIZE_THRESHOLDS, DEFAULT_BACK_BUFFER_DURATION_MS,
                DEFAULT_RETAIN_BACK_BUFFER_FROM_KEYFRAME, emptyMap()) {
                override fun shouldContinueLoading(parameters: androidx.media3.exoplayer.LoadControl.Parameters): Boolean {
                    if (!super.shouldContinueLoading(parameters)) return false
                    val window = zapBuffer ?: return true
                    return !window.deferNextLoad(
                        SystemClock.elapsedRealtime(), parameters.bufferedDurationUs,
                        parameters.playWhenReady, parameters.rebuffering, parameters.playbackSpeed,
                    )
                }

                override fun shouldStartPlayback(parameters: androidx.media3.exoplayer.LoadControl.Parameters): Boolean {
                    if (sony) {
                        // Only shorten Sony live startup. Replay and recovery use Media3 defaults.
                        if (!catchup && !parameters.rebuffering &&
                            Util.getPlayoutDurationForMediaDuration(parameters.bufferedDurationUs, parameters.playbackSpeed) >=
                                SONY_LIVE_START_MS * 1000L) return true
                    } else if (startClock?.target != null && parameters.bufferedDurationUs >=
                        (if (parameters.rebuffering) 180_000L else 60_000L)) return true
                    return super.shouldStartPlayback(parameters)
                }
            }
        }
        Log.i("TV_PERF", "buffer_target bytes=${if (defaultBufferForBenchmark) "auto" else BUFFER_TARGET_BYTES}" +
            if (sony && !defaultBufferForBenchmark) " liveStartMs=$SONY_LIVE_START_MS sonyLiveClock=$sonyLiveClock" else "")
        return ExoPlayer.Builder(appContext, renderers).setLoadControl(loadPolicy).build().apply {
            setAudioAttributes(
                AudioAttributes.Builder().setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),
                true,
            )
            if (fccEnabled && measureMotion) {
                var frameRequest = -1
                var count = 0
                val samples = StringBuilder()
                setVideoFrameMetadataListener { pts,releaseNs,_,_ ->
                    val id = request
                    if (frameRequest != id) {
                        frameRequest = id
                        count = 0
                        samples.setLength(0)
                    }
                    if (count < 112) {
                        samples.append(pts).append('/').append(releaseNs).append(',')
                        count++
                        if (count % 8 == 0) {
                            Log.i("ZapMotion","frames r=$id n=$count samples=$samples")
                            samples.setLength(0)
                        }
                    }
                }
            }
            addListener(object : Player.Listener {
                override fun onEvents(player: Player, events: Player.Events) {
                    if (mediaId == null || player.currentMediaItem?.mediaId != mediaId) return
                    if (events.contains(Player.EVENT_PLAY_WHEN_READY_CHANGED) ||
                        events.contains(Player.EVENT_PLAYBACK_SUPPRESSION_REASON_CHANGED)) {
                        startClock?.allowPlayback(!inBackground && player.playWhenReady &&
                            player.playbackSuppressionReason == Player.PLAYBACK_SUPPRESSION_REASON_NONE, this@SonyTvPlayback.player)
                    }
                    if (preloading != null && events.contains(Player.EVENT_PLAYER_ERROR)) {
                        handler.post { if (preloading != null && player.playerError != null) stop() }
                        return
                    }
                    if (events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED)) {
                        if (player.playbackState == Player.STATE_READY && readyAt == null) {
                            readyAt = SystemClock.elapsedRealtime()
                            liveTrace?.snapshot("ready")
                            if (fccEnabled) Log.i("ZapMotion","ready r=$request t=$readyAt buffered=${player.totalBufferedDuration}")
                        }
                        if (frameRendered && !inBackground && player.playWhenReady &&
                            player.playbackState == Player.STATE_BUFFERING
                        ) {
                            if (rebufferAt == null) {
                                zapBuffer = null
                                rebufferAt = SystemClock.elapsedRealtime()
                                Log.i("TV_PERF", "rebuffer_start request=$request bytes=${allocator?.totalBytesAllocated}")
                                liveTrace?.snapshot("rebuffer_start")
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
                override fun onAudioUnderrun(eventTime: AnalyticsListener.EventTime, bufferSize: Int, bufferSizeMs: Long,
                    elapsedSinceLastFeedMs: Long) {
                    if (measureMotion) Log.i("ZapClock","underrun r=$request gapMs=$elapsedSinceLastFeedMs")
                    if (sony) Log.w("TV_PERF", "audio_underrun request=$request gapMs=$elapsedSinceLastFeedMs")
                    if (!inBackground && liveTrace != null && isCurrent(eventTime)) liveTrace?.underrun()
                }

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
                        if (measureMotion) Log.i("ZapClock","format r=$request mime=$videoSampleMime w=${format.width} h=${format.height}")
                        if (fccEnabled && !catchup) {
                            val current = source
                            val mime = format.sampleMimeType
                            if (current != null && mime != null) liveFormats[current.uri] = mime
                        }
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
                    liveTrace?.snapshot("first_frame", eventTime.totalBufferedDurationMs, renderTimeMs)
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
                    val generation = tuneGeneration
                    val selection = streamRevision
                    val destination = surface
                    val publish = publish@{
                        if (generation != tuneGeneration || selection != selectionRevision ||
                            inBackground || destination !== surface || !isCurrent(eventTime)) return@publish
                        framePresented = true
                        liveTrace?.presented()
                        if (limitZapBuffer && liveHttp != null && playerReused && !resumedSource &&
                            !defaultBufferForBenchmark && !catchup
                        ) {
                            val id = request
                            zapBuffer = SonyZapBuffer(SystemClock.elapsedRealtime()) { bufferedUs ->
                                Log.i("TV_PERF", "zap_defer_load request=$id bufferedMs=${bufferedUs / 1000}")
                            }
                        }
                        if (fccEnabled) {
                            visibleOutput = destination
                            presentLayers(destination,request)
                            if (badgeRequest == request) badge?.presented()
                            videoSampleMime?.takeIf { liveSwitch }?.let { resident?.prepareOther(it) }
                            Log.i("TV_PERF","zap_show request=$request channel=${source?.serial} t=${SystemClock.elapsedRealtime()} frame=$renderTimeMs slot=${liveOutputs.indexOf(surface)}")
                        }
                        if (!catchup) {
                            source?.let { IptvTestChannel.rememberLiveSource(appContext, it.uri, it.userAgent) }
                        }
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
                    if (handoff != null && visibleOutput != null && destination !== visibleOutput) {
                        handoff.firstFrame(mediaId, destination, publish)
                    } else if (fccEnabled) publish() else verifySurfaceFrame(output,publish)
                    sendState()
                }
            })
        }
    }

    private fun finishRebuffer(reason: String) {
        val started = rebufferAt ?: return
        Log.i("TV_PERF", "rebuffer_end request=$request ms=${SystemClock.elapsedRealtime() - started} reason=$reason")
        liveTrace?.snapshot("rebuffer_end")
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
        if (pendingRecovery) return
        if (error != null && liveSwitch && resident?.enabled == true && !retryingResident &&
            (error.errorCode in 4001..4006 || error.errorCode == PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK)) {
            val failed=source
            pendingRecovery=true
            retryingResident=true
            resident.enabled=false
            resident.clear()
            Log.w("TV_PERF","resident_fallback request=$request code=${error.errorCode}")
            handler.post {
                pendingRecovery=false
                if (failed != null && source === failed && !inBackground) tune(failed,retry=true)
            }
            return
        }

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
                "keepVideoVisible" to (liveSwitch && visibleOutput != null && error == null),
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
        liveTrace?.request = next.id
        wantsPlayback = true
        attachOutput()
        active.play()
        Log.i("TV_PERF", "startup_parallel_adopt")
        sendState()
        return true
    }

    private fun stop() {
        startClock?.target = null
        handoff?.clear()
        tuneGeneration++
        selectionRevision++
        previewSerial = null
        badgeRequest = null
        badge?.clearBadge()
        immediateTs?.cancel()
        immediateTs=null
        liveSwitch=false
        visibleOutput=null
        resident?.clear()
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
        liveTrace?.cancel()
        zapBuffer = null
        inBackground = true
        if (fccEnabled && visibleOutput != null && surface !== visibleOutput) mediaId = null
        startClock?.allowPlayback(false, player)
        handoff?.clear()
        tuneGeneration++
        selectionRevision++
        previewSerial = null
        badgeRequest = null
        badge?.clearBadge()
        immediateTs?.retire()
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
        startClock?.allowPlayback(wantsPlayback, player)
        handler.removeCallbacks(releaseInBackground)
        val previous = source ?: return
        val active = player
        if (active == null || mediaId == null || active.currentMediaItem?.mediaId != mediaId) {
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
        detachPlayer()?.release()
    }

    private fun retireLiveDownloads(nextRequest: Int? = null): SonyRequestOverlap? {
        val oldRequest = liveTrace?.request ?: request
        val overlap = if (liveHttp != null && nextRequest != null) {
            SonyRequestOverlap { count, first, drained, both ->
                Log.i("TV_PERF", "live_http_overlap oldRequest=$oldRequest request=$nextRequest " +
                    "oldActive=$count firstNewUs=$first oldDrainedUs=$drained overlapUs=$both")
            }
        } else null
        liveHttp?.let { calls ->
            val started = SystemClock.elapsedRealtime()
            calls.retire { count ->
                overlap?.oldDrained(count)
                val elapsed = SystemClock.elapsedRealtime() - started
                Log.i("TV_PERF", "live_http_drained request=$oldRequest active=$count ms=$elapsed")
            }
            liveHttp = null
        }
        liveTrace?.cancel()
        liveTrace = null
        immediateHls?.discard()
        immediateHls = null
        return overlap
    }

    private fun detachPlayer(): ExoPlayer? {
        videoCodecPreparation?.clear()
        videoCodecPreparation?.identify(null)
        videoSampleMime = null
        retireLiveDownloads()
        startupTrace?.finish()
        startupTrace = null
        val active = player
        player = null
        mediaId = null
        allocator = null
        if (!fccEnabled) playerSurface?.takeIf { it !== surface }?.let { surfaceHost?.removeView(it) }
        playerSurface = null
        frameRendered = false
        resetPresentation()
        reportedVideoSize = VideoSize.UNKNOWN
        return active
    }

    fun dispose() {
        stop()
        resident?.close()
        videoCodecPreparation?.dispose()
        surface = null
        surfaceHost = null
        channel.setMethodCallHandler(null)
    }
}
