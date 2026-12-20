package com.aiyakuaile.tvlive

import android.content.Context
import android.os.Handler
import androidx.media3.exoplayer.ExoPlayer
import android.os.Build
import androidx.media3.common.util.Util
import androidx.media3.exoplayer.audio.DefaultAudioSink
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import java.nio.ByteBuffer
import kotlin.math.abs

/** Short video-led join for live TV. All timing state is owned by ExoPlayer's playback thread. */
@UnstableApi
internal class LiveStartClock(
    private val measure: Boolean,
    private val hlgHint: (String?) -> Boolean,
    private val uhdLeadUs: Long,
    private val traceForItem: ((String?) -> FirstAccessTrace?)?,
    private val beforeFirstRelease: (String) -> Unit,
) {
    @Volatile var directHevcTarget: String? = null
    @Volatile var target: String? = null
    @Volatile var catchupHandoffTarget: String? = null
    @Volatile private var playing = true

    fun allowPlayback(allowed: Boolean, player: ExoPlayer?) {
        if (playing == allowed) return
        playing = allowed
        // Focus/suppression notifications can arrive on the UI thread after a renderer pause.
        // Honour an explicit pause even if the startup clock initially saw it as rebuffering.
        if (!allowed && player != null) Handler(player.playbackLooper).post {
            if (!playing && audioStarted) {
                audio?.pause()
                audioStarted = false
            }
        }
    }
    private var item: String? = null
    private var originPts = C.TIME_UNSET
    private var originNs = 0L
    private var correctionUs = 0L
    private var lastUpdateNs = 0L
    private var lastPts = C.TIME_UNSET
    private var normal = false
    private var frames = 0
    private var audio: AudioSink? = null
    private var candidatePts = C.TIME_UNSET
    private var candidateNs = 0L
    private var firstRealNs = 0L
    private var firstRealPts = C.TIME_UNSET
    private var audioAccepted = false
    private var firstAudioNs = 0L
    private var audioStarted = false
    private var lastAudioPos = AudioSink.CURRENT_POSITION_NOT_SET
    private var audioMoving = false
    private var lastVideoReleaseNs = 0L
    private var lastAudioAdvanceNs = 0L
    private var lastProbeNs = 0L

    private fun reset(id: String?) {
        item = id
        originPts = C.TIME_UNSET
        correctionUs = 0L
        lastPts = C.TIME_UNSET
        normal = false
        lastVideoReleaseNs = 0L
        frames = 0
        candidatePts = C.TIME_UNSET
        firstRealNs = 0L
        firstRealPts = C.TIME_UNSET
        audioAccepted = false
        firstAudioNs = 0L
        lastAudioPos = AudioSink.CURRENT_POSITION_NOT_SET
        audioMoving = false
        lastAudioAdvanceNs = 0L
        lastProbeNs = 0L
    }

    private fun active() = playing && item != null && item == target
    private fun projected(now: Long) = originPts + (now - originNs) / 1000 + correctionUs

    fun createAudioSink(context: Context, floats: Boolean, speed: Boolean): AudioSink {
        val provider = DefaultAudioSink.AudioTrackProvider.DEFAULT
        val sizes = DefaultAudioSink.AudioTrackBufferSizeProvider.DEFAULT
        val sink = DefaultAudioSink.Builder(context)
            .setEnableFloatOutput(floats).setEnableAudioOutputPlaybackParameters(speed)
            .setAudioTrackBufferSizeProvider { minimum, encoding, mode, frameSize, rate, bitrate, maxSpeed ->
                if (target != null && mode == DefaultAudioSink.OUTPUT_MODE_PCM && frameSize > 0) {
                    maxOf((minimum + frameSize - 1) / frameSize,rate / 12) * frameSize
                } else sizes.getBufferSizeInBytes(minimum,encoding,mode,frameSize,rate,bitrate,maxSpeed)
            }
            .setAudioTrackProvider { config, attributes, session, ctx ->
                val track = provider.getAudioTrack(config,attributes,session,ctx)
                if (target != null && Build.VERSION.SDK_INT >= 31 && Util.isEncodingLinearPcm(config.encoding)) {
                    val threshold = minOf(track.bufferSizeInFrames,config.sampleRate/50).coerceAtLeast(1)
                    try {
                        track.setStartThresholdInFrames(threshold)
                    } catch (e: IllegalStateException) {
                        Log.w("TV_PERF", "Audio output kept its device startup threshold", e)
                    }
                }
                if (measure) Log.i("ZapClock","track id=$item rate=${config.sampleRate} enc=${config.encoding} frames=${track.bufferSizeInFrames}")
                track
            }.build()
        audio = sink
        return object : ForwardingAudioSink(sink) {
            private var pcmRate = 0
            private var pcmFrameSize = 0
            private var primed = false
            private var silence: ByteBuffer? = null
            private var silencePts = 0L

            override fun configure(inputFormat: Format, specifiedBufferSize: Int, outputChannels: IntArray?) {
                super.configure(inputFormat,specifiedBufferSize,outputChannels)
                pcmRate = inputFormat.sampleRate
                pcmFrameSize = if (inputFormat.sampleMimeType == "audio/raw" && Util.isEncodingLinearPcm(inputFormat.pcmEncoding) &&
                    inputFormat.pcmEncoding != C.ENCODING_PCM_8BIT)
                    Util.getPcmFrameSize(inputFormat.pcmEncoding,inputFormat.channelCount) else 0
            }

            override fun play() {
                super.play()
                audioStarted = true
            }

            override fun pause() {
                // In the bounded video-led join, Media3 may transiently leave READY between
                // two live packets. Keep the audible clock advancing while video is scheduled.
                if (active() && !normal && originPts != C.TIME_UNSET &&
                    System.nanoTime()-originNs in 0..4_000_000_000L) return
                audioStarted = false
                super.pause()
            }

            override fun reset() {
                super.reset()
                audioStarted = false
                primed = false
                silence = null
            }

            override fun flush() {
                super.flush()
                primed = false
                silence = null
                audioAccepted = false
                audioMoving = false
                lastAudioPos = AudioSink.CURRENT_POSITION_NOT_SET
                firstAudioNs = 0L
            }

            override fun handleBuffer(buffer: ByteBuffer, pts: Long, units: Int): Boolean {
                // Complete any partial prefix on the same buffer even if focus or source
                // eligibility changed between writes. flush() clears it on a stream reset.
                silence?.let { prefix ->
                    if (!super.handleBuffer(prefix,silencePts,1)) return false
                    silence = null
                    primed = true
                }
                if (active() && !normal && !audioAccepted) {
                    val now = System.nanoTime()
                    if (firstAudioNs == 0L) firstAudioNs = now
                    if (!audioStarted && pcmFrameSize > 0) play()
                    if (!primed && pcmFrameSize > 0 && pcmRate > 0) {
                        // Start the mixer with a short silent prefix while the first real PCM
                        // buffer remains owned by the renderer. It may be retried on backpressure.
                        if (silence == null) {
                            silence = ByteBuffer.allocateDirect(pcmRate / 20 * pcmFrameSize)
                                .order(java.nio.ByteOrder.nativeOrder())
                            silencePts = pts - 50_000
                        }
                        if (!super.handleBuffer(silence!!,silencePts,1)) return false
                        silence = null
                        primed = true
                    }
                    if (candidatePts == C.TIME_UNSET && now-firstAudioNs < 350_000_000L) return false
                    if (candidatePts != C.TIME_UNSET && now-candidateNs < 500_000_000L &&
                        pts < candidatePts - 12_000) {
                        buffer.position(buffer.limit())
                        return true
                    }
                    // If the audio elementary stream begins later in programme time, let video
                    // run through that genuine lead before sending the first non-silent block.
                    if (candidatePts != C.TIME_UNSET && pts-candidatePts in 100_000..2_000_000 &&
                        now < candidateNs + (pts-candidatePts-60_000)*1000) return false
                    if (primed) super.handleDiscontinuity()
                    firstRealPts = pts
                    firstRealNs = now
                    if (measure) Log.i("ZapClock","audio_start id=$item pts=$pts ns=$now")
                }
                audioAccepted = true
                val consumed = super.handleBuffer(buffer, pts, units)
                if (measure && consumed && frames < 75) Log.i("ZapClock","pcm id=$item pts=$pts ns=${System.nanoTime()}")
                return consumed
            }
        }
    }

    fun renderer(builder: MediaCodecVideoRenderer.Builder): MediaCodecVideoRenderer =
        object : MediaCodecVideoRenderer(builder) {
            private var streamId: String? = null
            private var markedCatchup: String? = null

            override fun onInputFormatChanged(
                holder: androidx.media3.exoplayer.FormatHolder,
            ): androidx.media3.exoplayer.DecoderReuseEvaluation? {
                val format = holder.format
                val color = format?.colorInfo
                if (format != null && color != null && format.sampleMimeType == "video/hevc" &&
                    color.colorSpace == C.COLOR_SPACE_BT2020 && color.colorTransfer == Format.NO_VALUE &&
                    color.lumaBitdepth == 10 && hlgHint(streamId)) {
                    val hlg = color.buildUpon().setColorTransfer(C.COLOR_TRANSFER_HLG).build()
                    holder.format = format.buildUpon().setColorInfo(hlg).build()
                    if (measure) Log.i("TV_PERF","hlg_hint id=$streamId")
                }
                return super.onInputFormatChanged(holder)
            }

            override fun onQueueInputBuffer(buffer: androidx.media3.decoder.DecoderInputBuffer) {
                if (buffer.isKeyFrame) traceForItem?.invoke(streamId)?.sample(buffer)
                super.onQueueInputBuffer(buffer)
            }

            override fun onStreamChanged(formats: Array<Format>, startPositionUs: Long, offsetUs: Long,
                                         mediaPeriodId: MediaSource.MediaPeriodId) {
                val index = timeline.getIndexOfPeriod(mediaPeriodId.periodUid)
                streamId = if (index == C.INDEX_UNSET) null else {
                    val win = timeline.getPeriod(index, Timeline.Period()).windowIndex
                    timeline.getWindow(win, Timeline.Window()).mediaItem.mediaId
                }
                reset(streamId)
                super.onStreamChanged(formats, startPositionUs, offsetUs, mediaPeriodId)
            }

            override fun onPositionReset(positionUs: Long, joining: Boolean, sampleStreamIsResetToKeyFrame: Boolean) {
                reset(streamId)
                super.onPositionReset(positionUs, joining, sampleStreamIsResetToKeyFrame)
            }

            override fun isReady(): Boolean {
                // A frame already scheduled on the surface covers this short input-queue gap.
                return super.isReady() || (active() && lastVideoReleaseNs > 0 &&
                    System.nanoTime()-lastVideoReleaseNs in -40_000_000L..60_000_000L)
            }

            override fun onDisabled() {
                reset(null)
                // Leave the next live Surface free for the prepared HEVC decoder.
                if (directHevcTarget != null && directHevcTarget == target) releaseCodec()
                super.onDisabled()
            }

            override fun onStopped() {
                if (!playing) normal = true
                super.onStopped()
            }

            override fun renderOutputBufferV21(codec: MediaCodecAdapter, index: Int, pts: Long, ns: Long) {
                val current = streamId
                if (current != null && current == catchupHandoffTarget && current != markedCatchup) {
                    // Arm the idle output for the first replay buffer while keeping Media3's clock.
                    markedCatchup = current
                    beforeFirstRelease(current)
                } else if (active() && originPts == C.TIME_UNSET) {
                    item?.let(beforeFirstRelease)
                }
                super.renderOutputBufferV21(codec,index,pts,ns)
                if (!active()) return
                val raw = pts + outputStreamOffsetUs
                if (originPts == C.TIME_UNSET) {
                    originPts = raw
                    originNs = ns
                    lastUpdateNs = ns
                }
                lastVideoReleaseNs = ns
                lastPts = raw
                if (measure && frames < 220) Log.i("ZapClock","frame id=$item pts=$raw ns=$ns")
                frames++
            }

            override fun processOutputBuffer(positionUs: Long, elapsedRealtimeUs: Long, codec: MediaCodecAdapter?,
                buffer: ByteBuffer?, bufferIndex: Int, bufferFlags: Int, sampleCount: Int, pts: Long,
                decodeOnly: Boolean, last: Boolean, format: Format): Boolean {
                val now = System.nanoTime()
                // On MiTV-MFTR0, the UHD video plane's present fence trails submission by
                // about 70ms. Compensate part of that measured delay once audio is advancing.
                val displayLeadUs = if (active() && format.width >= 3840 && format.height >= 2160)
                    uhdLeadUs else 0L
                if (active() && !decodeOnly && !last && codec != null && originPts == C.TIME_UNSET) {
                    if (candidatePts == C.TIME_UNSET) {
                        candidatePts = pts
                        candidateNs = now
                    }
                    // Give matching PCM a bounded opportunity to reach the output. A late/missing
                    // audio track cannot hold the first picture indefinitely.
                    val deadline = candidateNs + 120_000_000
                    if (now < deadline && (firstRealNs == 0L ||
                        now < firstRealNs + (candidatePts-firstRealPts+35_000).coerceIn(0,120_000)*1000)) return false
                }
                if (active() && originPts != C.TIME_UNSET && (measure || !normal) &&
                    audioStarted && now-lastProbeNs >= 15_000_000L) {
                    lastProbeNs = now
                    val pos = audio?.getCurrentPositionUs(false) ?: AudioSink.CURRENT_POSITION_NOT_SET
                    if (pos != AudioSink.CURRENT_POSITION_NOT_SET) {
                        if (lastAudioPos != AudioSink.CURRENT_POSITION_NOT_SET && pos > lastAudioPos) {
                            lastAudioAdvanceNs = now
                        }
                        audioMoving = lastAudioAdvanceNs != 0L && now-lastAudioAdvanceNs < 120_000_000L
                        lastAudioPos = pos
                        if (measure && frames < 220) Log.i("ZapClock","audio id=$item pts=$pos ns=$now")
                    }
                }
                if (active() && !normal && originPts != C.TIME_UNSET && codec != null && !decodeOnly && !last) {
                    val sinceLast = ((now-lastUpdateNs)/1000).coerceIn(0,100_000)
                    lastUpdateNs = now
                    val phase = lastAudioPos + (now-lastProbeNs)/1000 + displayLeadUs - projected(now)
                    // Hand off only once playback is advancing. Slew gradually if the device's
                    // output starts late, so catching up with audio never holds a single video frame.
                    if (audioMoving && audioStarted) {
                        correctionUs += phase.coerceIn(-sinceLast/6, sinceLast/6)
                        if (state == STATE_STARTED && abs(phase) <= 12_000 &&
                            abs(positionUs+displayLeadUs-projected(now)) <= 18_000) normal = true
                    }
                    if (!audioMoving && now-originNs > 1_000_000_000L && state == STATE_STARTED) {
                        val playerPhase = positionUs+displayLeadUs-projected(now)
                        correctionUs += playerPhase.coerceIn(-sinceLast/6, sinceLast/6)
                        if (abs(playerPhase) <= 12_000) normal = true
                    }
                    if (abs(pts-projected(now)) > 2_000_000) normal = true
                    if (!normal) {
                        val relative = pts-outputStreamOffsetUs
                        val early = pts-projected(now)
                        if (pts <= lastPts || early < -80_000) {
                            skipOutputBuffer(codec,bufferIndex,relative)
                            return true
                        }
                        if (early > 40_000) return false
                        renderOutputBufferV21(codec,bufferIndex,relative,now+early.coerceAtLeast(0)*1000)
                        return true
                    }
                }
                val mediaPosition = if (normal) positionUs + displayLeadUs else positionUs
                return super.processOutputBuffer(mediaPosition,elapsedRealtimeUs,codec,buffer,bufferIndex,
                    bufferFlags,sampleCount,pts,decodeOnly,last,format)
            }
        }
}
