package com.aiyakuaile.tvlive

import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.media.tv.TvContract
import android.media.tv.TvContract.Channels
import android.net.Uri
import android.util.Log

internal object IptvTestChannel {
    const val TAG = "IptvTvInput"

    private const val PREFS = "iptv_tv_input"
    private const val LAST_URI = "last_live_uri"
    private const val LAST_AGENT = "last_live_user_agent"
    private const val CHANNEL_URI = "channel_uri"
    private const val STREAM_URI = "stream_uri"
    private const val STREAM_AGENT = "stream_user_agent"

    data class Source(val uri: Uri, val userAgent: String?)

    fun inputId(context: Context): String =
        ComponentName(context, IptvInputService::class.java).flattenToShortString()

    fun rememberLiveSource(context: Context, url: String, userAgent: String?) {
        val uri = Uri.parse(url)
        if ((uri.scheme != "http" && uri.scheme != "https") || uri.host.isNullOrEmpty()) return
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getString(LAST_URI, null) == url && prefs.getString(LAST_AGENT, null) == userAgent) {
            return
        }
        prefs.edit().putString(LAST_URI, url).putString(LAST_AGENT, userAgent).apply()
        Log.i(TAG, "Captured a played live source")
    }

    @Synchronized
    fun configure(context: Context): Uri? {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val stream = prefs.getString(LAST_URI, null) ?: return null
        val inputId = inputId(context)
        val resolver = context.contentResolver
        val existing = resolver.query(
            TvContract.buildChannelsUriForInput(inputId),
            arrayOf(Channels._ID),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) TvContract.buildChannelUri(cursor.getLong(0)) else null
        }

        val channel = existing ?: checkNotNull(resolver.insert(Channels.CONTENT_URI, ContentValues().apply {
            put(Channels.COLUMN_INPUT_ID, inputId)
            put(Channels.COLUMN_TYPE, Channels.TYPE_OTHER)
            put(Channels.COLUMN_SERVICE_TYPE, Channels.SERVICE_TYPE_AUDIO_VIDEO)
            put(Channels.COLUMN_DISPLAY_NUMBER, "1")
            put(Channels.COLUMN_DISPLAY_NAME, context.getString(R.string.iptv_input_channel))
            put(Channels.COLUMN_SEARCHABLE, 0)
        })) { "TV Provider did not return a channel URI" }

        check(prefs.edit()
            .putString(CHANNEL_URI, channel.toString())
            .putString(STREAM_URI, stream)
            .putString(STREAM_AGENT, prefs.getString(LAST_AGENT, null))
            .commit()) { "Could not save the selected stream" }
        Log.i(TAG, "Configured test channel " + channel.lastPathSegment)
        return channel
    }

    fun sourceFor(context: Context, channel: Uri): Source? {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getString(CHANNEL_URI, null) != channel.toString()) return null
        val stream = prefs.getString(STREAM_URI, null) ?: return null
        return Source(Uri.parse(stream), prefs.getString(STREAM_AGENT, null))
    }
}
