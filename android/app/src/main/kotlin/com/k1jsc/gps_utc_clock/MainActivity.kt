package com.k1jsc.gps_utc_clock

import android.Manifest
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var audio: AudioCapture? = null
    private var rig: RigChannel? = null
    private var pendingMic: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val capture = AudioCapture(applicationContext)
        audio = capture
        MethodChannel(messenger, "gps_utc_clock/audio").setMethodCallHandler { call, result ->
            if (call.method == "requestPermission") requestMic(result) else capture.handle(call, result)
        }
        EventChannel(messenger, "gps_utc_clock/audio/pcm").setStreamHandler(capture)
        val rigChannel = RigChannel(applicationContext)
        rig = rigChannel
        MethodChannel(messenger, "gps_utc_clock/rig").setMethodCallHandler(rigChannel)
    }

    private fun requestMic(result: MethodChannel.Result) {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        pendingMic?.success(false)
        pendingMic = result
        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MIC_REQUEST)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == MIC_REQUEST) {
            pendingMic?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
            pendingMic = null
        }
    }

    override fun onDestroy() {
        audio?.stop()
        rig?.dispose()
        super.onDestroy()
    }

    companion object {
        private const val MIC_REQUEST = 4711
    }
}
