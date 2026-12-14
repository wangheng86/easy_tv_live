package com.aiyakuaile.tvlive

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri

/** One private snapshot. No playlist enumeration, channel selection or write API. */
class LastLiveProvider : ContentProvider() {
    override fun onCreate() = true

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): Cursor {
        val app = requireNotNull(context)
        if (callingPackage != "com.aiyakuaile.easyhome" || uri.path != "/last") {
            throw SecurityException("Unknown preview client")
        }
        val snapshot = app.getSharedPreferences("last_live", Context.MODE_PRIVATE)
            .getString("snapshot", null)
        return MatrixCursor(arrayOf("snapshot"), 1).apply {
            if (snapshot != null) addRow(arrayOf<Any>(snapshot))
        }
    }

    override fun getType(uri: Uri) = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?): Int =
        throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, args: Array<out String>?): Int =
        throw UnsupportedOperationException()
}
