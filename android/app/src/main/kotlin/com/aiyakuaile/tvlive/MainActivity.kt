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

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val isMt5893 = Build.BOARD.equals("mt5893", ignoreCase = true)
        MethodChannel(messenger, "easyiptv/playback").setMethodCallHandler { call, result ->
            when (call.method) {
                "usesNativeVideoSurface" -> result.success(isMt5893)
                else -> result.notImplemented()
            }
        }
        if (isMt5893) {
            val config = packageManager.getApplicationInfo(packageName, PackageManager.GET_META_DATA).metaData
            val source = config?.getString("easyiptv.sonyStartupSource").orEmpty()
            val codecs = config?.getString("easyiptv.sonyStartupCodecs").orEmpty()
            val launchCache = if (source.isNotBlank() && codecs.isNotBlank()) {
                SonyLiveLaunchCache(applicationContext, source, codecs)
            } else null
            val playback = SonyTvPlayback(this, messenger, launchCache)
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
