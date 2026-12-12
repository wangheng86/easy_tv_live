package com.aiyakuaile.tvlive

import android.app.Activity
import android.content.Intent
import android.media.tv.TvInputInfo
import android.media.tv.TvView
import android.net.Uri
import android.os.Bundle
import android.util.Log
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

class IptvInputSetupActivity : Activity() {
    private lateinit var preview: TvView
    private lateinit var status: TextView
    private var channel: Uri? = null
    private var started = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        title = getString(R.string.iptv_input_label)
        status = TextView(this).apply {
            setText(R.string.iptv_input_setup)
            textSize = 20f
        }
        preview = TvView(this).apply {
            setCallback(object : TvView.TvInputCallback() {
                override fun onVideoAvailable(inputId: String) {
                    status.setText(R.string.iptv_input_playing)
                    Log.i(IptvTestChannel.TAG, "TV view reports video available")
                }

                override fun onVideoUnavailable(inputId: String, reason: Int) {
                    status.text = getString(R.string.iptv_input_unavailable, reason)
                }

                override fun onConnectionFailed(inputId: String) {
                    status.setText(R.string.iptv_input_disconnected)
                    Log.w(IptvTestChannel.TAG, "TV view connection failed")
                }

                override fun onDisconnected(inputId: String) = onConnectionFailed(inputId)
            })
        }
        val done = Button(this).apply {
            setText(android.R.string.ok)
            setOnClickListener {
                channel?.let {
                    setResult(RESULT_OK, Intent().setData(it)
                        .putExtra(TvInputInfo.EXTRA_INPUT_ID, IptvTestChannel.inputId(this@IptvInputSetupActivity)))
                }
                finish()
            }
        }
        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(status)
            addView(preview, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(done)
        })
        done.requestFocus()

        Thread {
            try {
                val configured = IptvTestChannel.configure(applicationContext)
                runOnUiThread {
                    if (isFinishing || isDestroyed) return@runOnUiThread
                    channel = configured
                    if (configured == null) {
                        status.setText(R.string.iptv_input_play_first)
                    } else if (started) {
                        tune(configured)
                    }
                }
            } catch (error: RuntimeException) {
                Log.w(IptvTestChannel.TAG, "Setup failed: " + error.javaClass.simpleName)
                runOnUiThread { status.setText(R.string.iptv_input_setup_failed) }
            }
        }.start()
    }

    override fun onStart() {
        super.onStart()
        started = true
        channel?.let(::tune)
    }

    override fun onStop() {
        started = false
        preview.reset()
        super.onStop()
    }

    private fun tune(channel: Uri) {
        status.setText(R.string.iptv_input_connecting)
        preview.tune(IptvTestChannel.inputId(this), channel)
        preview.setStreamVolume(0f)
    }
}
