package com.aiyakuaile.tvlive

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.TextView
import android.util.Log
import kotlin.math.roundToInt

/** A single text view so consecutive key presses replace the previous target immediately. */
internal class ChannelBadge(host: FrameLayout) : TextView(host.context) {
    private var revision = 0L
    private var drawn = 0L
    private var target: Int? = null
    private val dismiss = Runnable {
        val token = revision
        animate().alpha(0f).setDuration(150).withEndAction {
            if (revision == token) clearBadge()
        }.start()
    }

    init {
        fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        setTextColor(Color.WHITE)
        setSingleLine()
        ellipsize = TextUtils.TruncateAt.END
        setPadding(dp(13), dp(6), dp(13), dp(6))
        background = GradientDrawable().apply {
            setColor(0xDB14181E.toInt())
            cornerRadius = dp(6).toFloat()
        }
        isClickable = false
        isFocusable = false
        visibility = View.INVISIBLE
        host.addView(this, FrameLayout.LayoutParams(-2, -2, Gravity.TOP or Gravity.RIGHT).apply {
            marginStart = dp(24)
            marginEnd = dp(24)
            topMargin = dp(22)
        })
    }

    fun showTarget(serial: Int, title: String) {
        revision++
        target = serial
        removeCallbacks(dismiss)
        animate().cancel()
        text = if (title.isBlank()) serial.toString() else "$serial  ·  $title"
        alpha = 1f
        visibility = View.VISIBLE
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (drawn != revision) {
            drawn = revision
            Log.i("TV_PERF", "zap_badge_draw serial=$target t=${android.os.SystemClock.uptimeMillis()}")
        }
    }

    fun presented() {
        if (target != null) {
            removeCallbacks(dismiss)
            postDelayed(dismiss, 900)
        }
    }

    fun clearBadge() {
        revision++
        removeCallbacks(dismiss)
        animate().cancel()
        target = null
        visibility = View.INVISIBLE
    }
}
