package com.aiyakuaile.tvlive

import android.net.Uri
import android.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.hls.playlist.DefaultHlsPlaylistParserFactory
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistParserFactory
import androidx.media3.exoplayer.upstream.ParsingLoadable
import java.security.MessageDigest

@UnstableApi
internal class SonyHlsStartupHint private constructor(
    private val codecs: String,
    private val delegate: HlsPlaylistParserFactory = DefaultHlsPlaylistParserFactory(),
) : HlsPlaylistParserFactory by delegate {
    override fun createPlaylistParser(): ParsingLoadable.Parser<HlsPlaylist> {
        val parser = delegate.createPlaylistParser()
        return ParsingLoadable.Parser { uri, input -> withCodecs(parser.parse(uri, input)) }
    }

    private fun withCodecs(playlist: HlsPlaylist): HlsPlaylist {
        val master = playlist as? HlsMultivariantPlaylist ?: return playlist
        val variant = master.variants.singleOrNull() ?: return master
        // Explicit rendition, caption and codec declarations take precedence over a hint.
        if (variant.format.codecs != null || master.tags.any { it.startsWith("#EXT-X-MEDIA:") }) {
            return master
        }
        val format = variant.format.buildUpon().setCodecs(codecs).build()
        Log.i("TV_PERF", "startup_verified_codecs")
        return HlsMultivariantPlaylist(
            master.baseUri, master.tags, listOf(variant.copyWithFormat(format)),
            master.videos, master.audios, master.subtitles, master.closedCaptions,
            master.muxedAudioFormat, master.muxedCaptionFormats, master.hasIndependentSegments,
            master.variableDefinitions, master.sessionKeyDrmInitData,
        )
    }

    companion object {
        fun match(uri: Uri, sourceHash: String?, codecs: String?): SonyHlsStartupHint? {
            if (sourceHash.isNullOrEmpty() || codecs.isNullOrEmpty() ||
                !uri.path.orEmpty().endsWith(".m3u8", ignoreCase = true)
            ) return null
            val identity = "${uri.scheme}://${uri.encodedAuthority}${uri.encodedPath}"
            val actualHash = MessageDigest.getInstance("SHA-256").digest(identity.toByteArray())
                .joinToString("") { "%02x".format(it) }
            return if (actualHash == sourceHash) SonyHlsStartupHint(codecs) else null
        }
    }
}
