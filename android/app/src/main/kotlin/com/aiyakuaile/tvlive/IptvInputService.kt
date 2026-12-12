package com.aiyakuaile.tvlive

import android.content.Context
import android.media.tv.TvInputManager
import android.media.tv.TvInputService
import android.net.Uri
import android.util.Log
import android.view.Surface
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory

@UnstableApi
class IptvInputService : TvInputService() {
    override fun onCreateSession(inputId: String): Session? =
        if (inputId == IptvTestChannel.inputId(this)) PlaybackSession(applicationContext) else null

    private class PlaybackSession(private val appContext: Context) : Session(appContext) {
        private var player: ExoPlayer? = null
        private var output: Surface? = null
        private var volume = 1f
        private var captionEnabled = false

        override fun onTune(channelUri: Uri): Boolean {
            onReleasePlayer()
            val source = IptvTestChannel.sourceFor(appContext, channelUri)
            if (source == null) {
                notifyVideoUnavailable(TvInputManager.VIDEO_UNAVAILABLE_REASON_UNKNOWN)
                return false
            }

            val http = DefaultHttpDataSource.Factory().setAllowCrossProtocolRedirects(true)
            source.userAgent?.takeIf { it.isNotBlank() }?.let(http::setUserAgent)
            val upstream = DefaultDataSource.Factory(appContext, http)
            val playback = ExoPlayer.Builder(appContext)
                .setMediaSourceFactory(DefaultMediaSourceFactory(upstream))
                .build()
            player = playback
            var hasFrame = false
            playback.addListener(object : Player.Listener {
                override fun onRenderedFirstFrame() {
                    if (player !== playback) return
                    hasFrame = true
                    notifyVideoAvailable()
                    Log.i(IptvTestChannel.TAG, "TV input rendered first frame")
                }

                override fun onPlaybackStateChanged(state: Int) {
                    if (player !== playback) return
                    when (state) {
                        Player.STATE_BUFFERING ->
                            notifyVideoUnavailable(TvInputManager.VIDEO_UNAVAILABLE_REASON_BUFFERING)
                        Player.STATE_READY -> if (hasFrame && output != null) notifyVideoAvailable()
                    }
                }

                override fun onPlayerError(error: PlaybackException) {
                    if (player !== playback) return
                    notifyVideoUnavailable(TvInputManager.VIDEO_UNAVAILABLE_REASON_UNKNOWN)
                    Log.w(IptvTestChannel.TAG, "TV input playback error: " + error.errorCodeName)
                }
            })
            playback.setVideoSurface(output)
            playback.volume = volume
            onSetCaptionEnabled(captionEnabled)
            playback.setMediaItem(MediaItem.fromUri(source.uri))
            notifyVideoUnavailable(TvInputManager.VIDEO_UNAVAILABLE_REASON_TUNING)
            playback.prepare()
            playback.playWhenReady = output != null
            return true
        }

        override fun onSetSurface(surface: Surface?): Boolean {
            output = surface
            player?.setVideoSurface(surface)
            player?.playWhenReady = surface != null
            return true
        }

        override fun onSetStreamVolume(volume: Float) {
            this.volume = volume
            player?.volume = volume
        }

        override fun onSetCaptionEnabled(enabled: Boolean) {
            captionEnabled = enabled
            player?.let {
                it.trackSelectionParameters = it.trackSelectionParameters.buildUpon()
                    .setTrackTypeDisabled(androidx.media3.common.C.TRACK_TYPE_TEXT, !enabled)
                    .build()
            }
        }

        override fun onRelease() {
            onReleasePlayer()
            output = null
        }

        private fun onReleasePlayer() {
            val previous = player
            player = null
            previous?.release()
        }
    }
}
