package ru.piratetraktir.pirate_tavern

import android.content.Context
import android.net.wifi.WifiManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    private var performance: WifiManager.WifiLock? = null
    private var multicast: WifiManager.MulticastLock? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pirate_tavern/multicast")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquire" -> {
                        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                        if (wifi != null && performance == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            @Suppress("DEPRECATION")
                            performance = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "PirateTavern:Video").apply {
                                setReferenceCounted(false)
                                acquire()
                            }
                        }
                        if (call.arguments == true && multicast == null && wifi != null) {
                            multicast = wifi.createMulticastLock("PirateTavern:LAN").apply {
                                setReferenceCounted(false)
                                acquire()
                            }
                        }
                    }
                    "release" -> releaseMulticast()
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            }
    }

    private fun releaseMulticast() {
        multicast?.let { if (it.isHeld) it.release() }
        multicast = null
        performance?.let { if (it.isHeld) it.release() }
        performance = null
    }

    override fun onDestroy() {
        releaseMulticast()
        super.onDestroy()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        preferFastDisplay()
    }

    override fun onResume() {
        super.onResume()
        preferFastDisplay()
    }

    @Suppress("DEPRECATION")
    private fun preferFastDisplay() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val display = windowManager.defaultDisplay
        val current = display.mode
        val fastest = display.supportedModes
            .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
            .maxByOrNull { it.refreshRate } ?: return
        // Let Flutter's vsync follow the display at 90/120/144 Hz instead of
        // leaving a high-FPS decoded stream on the Android default 60 Hz mode.
        val params = window.attributes
        params.preferredDisplayModeId = fastest.modeId
        params.preferredRefreshRate = fastest.refreshRate
        window.attributes = params
    }
}
