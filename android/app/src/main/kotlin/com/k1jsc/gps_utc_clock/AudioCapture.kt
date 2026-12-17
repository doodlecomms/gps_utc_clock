package com.k1jsc.gps_utc_clock

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Receiver audio for the WWV decoder: mono 16-bit PCM from a chosen input
 * (the radio's USB audio, or the phone's microphone), in 100 ms buffers.
 *
 * Every buffer carries the phone wall-clock time (µs) at which its first
 * sample was taken. AudioRecord.getTimestamp gives the capture time of a
 * frame on the monotonic clock; that is moved onto the wall clock (the clock
 * being checked) with currentTimeMillis - nanoTime taken at the same moment.
 * The Dart side fits a line through all the buffer times, so jitter averages
 * out.
 */
class AudioCapture(private val context: Context) : EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    @Volatile private var sink: EventChannel.EventSink? = null
    @Volatile private var running = false
    private var thread: Thread? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun hasPermission(): Boolean =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasPermission" -> result.success(hasPermission())
            "filesDir" -> result.success(context.filesDir.absolutePath)
            "inputDevices" -> result.success(inputDevices())
            "start" -> start(call.argument<Int>("deviceId"), call.argument<Int>("sampleRate") ?: 8000, result)
            "stop" -> {
                stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun typeName(type: Int): String = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Phone microphone"
        AudioDeviceInfo.TYPE_USB_DEVICE -> "USB audio"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "USB headset"
        AudioDeviceInfo.TYPE_USB_ACCESSORY -> "USB accessory"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "Wired headset"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "Bluetooth"
        AudioDeviceInfo.TYPE_BLE_HEADSET -> "Bluetooth LE"
        AudioDeviceInfo.TYPE_TELEPHONY -> "Telephony"
        else -> "Input $type"
    }

    private fun isUsb(type: Int) = type == AudioDeviceInfo.TYPE_USB_DEVICE ||
        type == AudioDeviceInfo.TYPE_USB_HEADSET || type == AudioDeviceInfo.TYPE_USB_ACCESSORY

    private fun inputDevices(): List<Map<String, Any>> =
        audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
            .filter { it.type != AudioDeviceInfo.TYPE_TELEPHONY && it.type != AudioDeviceInfo.TYPE_REMOTE_SUBMIX }
            .map {
                mapOf(
                    "id" to it.id,
                    "name" to (it.productName?.toString() ?: ""),
                    "type" to it.type,
                    "typeName" to typeName(it.type),
                    "usb" to isUsb(it.type),
                    "address" to (it.address ?: ""),
                )
            }

    @SuppressLint("MissingPermission") // checked in start()
    private fun open(rate: Int, device: AudioDeviceInfo?): Pair<AudioRecord, String>? {
        val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minBuf <= 0) return null
        val unprocessed = audioManager.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        // No AGC or noise suppression: they would squash the ticks
        val sources = if (unprocessed) {
            listOf(MediaRecorder.AudioSource.UNPROCESSED to "unprocessed", MediaRecorder.AudioSource.VOICE_RECOGNITION to "voice recognition")
        } else {
            listOf(MediaRecorder.AudioSource.VOICE_RECOGNITION to "voice recognition", MediaRecorder.AudioSource.MIC to "mic")
        }
        for ((source, name) in sources) {
            val rec = try {
                AudioRecord.Builder()
                    .setAudioSource(source)
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(rate)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(maxOf(minBuf * 4, rate * 2))
                    .build()
            } catch (e: Exception) {
                null
            } ?: continue
            if (rec.state != AudioRecord.STATE_INITIALIZED) {
                rec.release()
                continue
            }
            if (device != null) rec.preferredDevice = device
            return rec to name
        }
        return null
    }

    private fun start(deviceId: Int?, wantedRate: Int, result: MethodChannel.Result) {
        if (!hasPermission()) {
            result.error("permission", "Microphone / audio input permission not granted", null)
            return
        }
        stop()
        val device = deviceId?.let { id ->
            audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.id == id }
        }
        if (deviceId != null && device == null) {
            result.error("device", "That audio input is no longer connected", null)
            return
        }
        var opened: Pair<AudioRecord, String>? = null
        var rate = 0
        for (r in linkedSetOf(wantedRate, 8000, 16000, 48000, 44100)) {
            opened = open(r, device)
            if (opened != null) {
                rate = r
                break
            }
        }
        if (opened == null) {
            result.error("open", "Could not open the audio input", null)
            return
        }
        val (rec, sourceName) = opened
        try {
            rec.startRecording()
        } catch (e: Exception) {
            rec.release()
            result.error("open", "Could not start recording: ${e.message}", null)
            return
        }
        running = true
        val t = Thread({ loop(rec, rate) }, "wwv-audio")
        t.priority = Thread.MAX_PRIORITY
        thread = t
        t.start()
        val routed = rec.routedDevice
        result.success(
            mapOf(
                "sampleRate" to rate,
                "source" to sourceName,
                "device" to (routed?.let { "${typeName(it.type)} ${it.productName ?: ""}".trim() } ?: ""),
            )
        )
    }

    private fun loop(rec: AudioRecord, rate: Int) {
        val frames = rate / 10
        val buf = ShortArray(frames)
        val ts = AudioTimestamp()
        var position = 0L // frames read so far
        try {
            while (running) {
                val n = rec.read(buf, 0, frames, AudioRecord.READ_BLOCKING)
                if (n < 0) {
                    val msg = "Audio read failed ($n)"
                    main.post { sink?.error("read", msg, null) }
                    break
                }
                if (n == 0) continue
                val nowNano = System.nanoTime()
                val wallMinusMono = System.currentTimeMillis() * 1_000_000L - System.nanoTime()
                val firstNano: Long
                val hw: Boolean
                if (rec.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS && ts.nanoTime > 0) {
                    // frame ts.framePosition was captured at ts.nanoTime
                    firstNano = ts.nanoTime + (position - ts.framePosition) * 1_000_000_000L / rate
                    hw = true
                } else {
                    // no hardware timestamp: assume the buffer just finished
                    firstNano = nowNano - n.toLong() * 1_000_000_000L / rate
                    hw = false
                }
                val wallUs = (firstNano + wallMinusMono) / 1000
                val bytes = ByteBuffer.allocate(n * 2).order(ByteOrder.LITTLE_ENDIAN)
                bytes.asShortBuffer().put(buf, 0, n)
                val event = mapOf("pcm" to bytes.array(), "wallUs" to wallUs, "frame" to position, "hw" to hw)
                position += n
                main.post { sink?.success(event) }
            }
        } finally {
            try {
                rec.stop()
            } catch (_: Exception) {
            }
            rec.release()
        }
    }

    fun stop() {
        running = false
        thread?.join(500)
        thread = null
    }
}
