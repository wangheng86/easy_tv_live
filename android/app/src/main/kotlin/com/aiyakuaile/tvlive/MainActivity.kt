package com.aiyakuaile.tvlive

import android.content.pm.PackageManager
import android.os.Build
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

@UnstableApi
class MainActivity : FlutterActivity() {
    private var sonyPlayback: SonyTvPlayback? = null

    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        if (event.action == android.view.KeyEvent.ACTION_DOWN && event.repeatCount == 0 &&
            event.keyCode in 19..20) {
            sonyPlayback?.lastZapKeyMs = event.eventTime
            android.util.Log.i("TV_PERF", "zap_key down=${event.eventTime} code=${event.keyCode}")
        }
        return super.dispatchKeyEvent(event)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val isMt5893 = Build.BOARD.equals("mt5893", ignoreCase = true)
        val isXiaomiMftr0 = Build.MANUFACTURER.equals("xiaomi", ignoreCase = true) &&
            Build.MODEL.equals("MiTV-MFTR0", ignoreCase = true)
        val usesNativeVideoSurface = isMt5893 || isXiaomiMftr0
        MethodChannel(messenger, "easyiptv/playback").setMethodCallHandler { call, result ->
            when (call.method) {
                "usesNativeVideoSurface" -> result.success(usesNativeVideoSurface)
                "saveLivePreview" -> {
                    val snapshot = call.arguments as? String
                    getSharedPreferences("last_live", MODE_PRIVATE).edit()
                        .putString("snapshot", snapshot).apply()
                    contentResolver.notifyChange(android.net.Uri.parse(
                        "content://com.aiyakuaile.tvlive.preview/last"), null)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        if (usesNativeVideoSurface) {
            val config = packageManager.getApplicationInfo(packageName, PackageManager.GET_META_DATA).metaData
            val source = config?.getString("easyiptv.sonyStartupSource").orEmpty()
            val codecs = config?.getString("easyiptv.sonyStartupCodecs").orEmpty()
            val launchCache = if (isMt5893 && source.isNotBlank() && codecs.isNotBlank()) {
                SonyLiveLaunchCache(applicationContext, source, codecs)
            } else null
            val playback = SonyTvPlayback(this, messenger, launchCache, fccEnabled = isXiaomiMftr0,
                sonyLiveClock = isMt5893 && Build.MANUFACTURER.equals("Sony", ignoreCase = true),
                limitZapBuffer = intent.getBooleanExtra("limitZapBuffer", false),
                measureMotion = intent.getBooleanExtra("measureZap", false), traceInput = intent.getBooleanExtra("traceZapInput", false))
            sonyPlayback = playback
            flutterEngine.platformViewsController.registry
                .registerViewFactory("easyiptv/sony-tv-surface", playback.viewFactory)
            playback.prepareLastLiveSource()
        }
    }

    override fun onStart() {
        super.onStart()
        sonyPlayback?.restoreFromBackground()
    }

    override fun onStop() {
        sonyPlayback?.pauseForBackground()
        super.onStop()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        sonyPlayback?.dispose()
        sonyPlayback = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
