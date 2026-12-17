package com.k1jsc.gps_utc_clock

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.hoho.android.usbserial.driver.UsbSerialProber
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** JNI entry points in librig-hamlib.so (cpp/rig-hamlib.c). */
object HamlibNative {
    @JvmStatic external fun listModels(list: MutableList<String>)
    @JvmStatic external fun modelInfo(model: Int, rxModesOut: LongArray): IntArray?
    @JvmStatic external fun rxRanges(model: Int): DoubleArray?
    @JvmStatic external fun setDebug(level: Int)
    @JvmStatic external fun open(
        model: Int, path: String, baud: Int, dataBits: Int, stopBits: Int, parity: String, handleOut: LongArray,
    ): Int
    @JvmStatic external fun close(handle: Long)
    @JvmStatic external fun getFreq(handle: Long, out: DoubleArray): Int
    @JvmStatic external fun setFreq(handle: Long, hz: Double): Int
    @JvmStatic external fun getMode(handle: Long, out: LongArray): Int
    @JvmStatic external fun setMode(handle: Long, mode: Long, width: Long): Int
    @JvmStatic external fun getPtt(handle: Long): Int
    @JvmStatic external fun errorText(code: Int): String
    @JvmStatic external fun version(): String
}

/**
 * MethodChannel "gps_utc_clock/rig": Hamlib on one background thread
 * (Hamlib isn't thread-safe), results back on the main thread. Receive only:
 * there is no call that keys the transmitter.
 */
class RigChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())
    private val rigThread = Executors.newSingleThreadExecutor { r -> Thread(r, "hamlib-rig") }
    private val usb = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private var loaded: Boolean? = null
    private var loadError: String? = null
    private var handle = 0L
    private var pendingUsb: MethodChannel.Result? = null

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            when (intent.action) {
                ACTION_USB_PERMISSION -> {
                    val ok = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                    pendingUsb?.success(ok)
                    pendingUsb = null
                }
                UsbManager.ACTION_USB_DEVICE_DETACHED -> RigUsbSerial.markGone()
            }
        }
    }

    init {
        RigUsbSerial.usbManager = usb
        val filter = IntentFilter().apply {
            addAction(ACTION_USB_PERMISSION)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(usbReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(usbReceiver, filter)
        }
    }

    fun dispose() {
        rigThread.execute { closeRig() }
        rigThread.shutdown()
        try {
            context.unregisterReceiver(usbReceiver)
        } catch (_: Exception) {
        }
    }

    private fun closeRig() {
        if (handle != 0L) {
            HamlibNative.close(handle)
            handle = 0L
        }
        RigUsbSerial.close()
    }

    private fun load(): Boolean {
        loaded?.let { return it }
        return try {
            System.loadLibrary("hamlib")
            System.loadLibrary("rig-hamlib")
            // debug builds log every CAT command and reply (logcat tag GpsUtcClockRig)
            if (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0) HamlibNative.setDebug(5) // RIG_DEBUG_TRACE
            true
        } catch (e: Throwable) {
            loadError = "Hamlib isn't available on this phone (${e.message})"
            false
        }.also { loaded = it }
    }

    /** Runs [work] on the rig thread; its return goes to Dart, a RigError becomes a PlatformException. */
    private fun onRig(result: MethodChannel.Result, work: () -> Any?) {
        rigThread.execute {
            try {
                val v = work()
                main.post { result.success(v) }
            } catch (e: RigError) {
                main.post { result.error("rig", e.message, null) }
            } catch (e: Throwable) {
                main.post { result.error("rig", e.message ?: e.toString(), null) }
            }
        }
    }

    private class RigError(message: String) : Exception(message)

    private fun check(rc: Int, what: String) {
        if (rc < 0) throw RigError("$what: ${HamlibNative.errorText(rc)}")
    }

    private fun needOpen(): Long {
        if (handle == 0L) throw RigError("The radio is not connected")
        return handle
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "load" -> onRig(result) {
                val ok = load()
                mapOf("ok" to ok, "error" to loadError, "version" to if (ok) HamlibNative.version() else "")
            }
            "models" -> onRig(result) {
                if (!load()) throw RigError(loadError ?: "Hamlib not loaded")
                val lines = ArrayList<String>()
                HamlibNative.listModels(lines)
                lines.mapNotNull { line ->
                    val f = line.split('\t')
                    if (f.size < 5) return@mapNotNull null
                    val id = f[0].toIntOrNull() ?: return@mapNotNull null
                    val portType = f[1].toIntOrNull() ?: -1
                    val hf = f[2] == "1"
                    // HF radios on a serial (CAT) cable, plus Hamlib's dummy radio for trying it out
                    if (id != 1 && (portType != 1 || !hf)) return@mapNotNull null
                    mapOf("id" to id, "mfg" to f[3], "name" to f[4])
                }.sortedWith(compareBy({ (it["mfg"] as String).lowercase() }, { (it["name"] as String).lowercase() }))
            }
            "rxRanges" -> {
                val model = call.argument<Int>("model") ?: 1
                onRig(result) {
                    if (!load()) throw RigError(loadError ?: "Hamlib not loaded")
                    HamlibNative.rxRanges(model)?.toList() ?: emptyList<Double>()
                }
            }
            "usbDevices" -> result.success(usbDevices())
            "requestUsbPermission" -> requestUsb(call.argument<Int>("deviceId") ?: -1, result)
            "connect" -> {
                val model = call.argument<Int>("model") ?: 1
                val deviceId = call.argument<Int>("deviceId")
                val portIndex = call.argument<Int>("port") ?: 0
                val baud = call.argument<Int>("baud") ?: 0
                onRig(result) { connect(model, deviceId, portIndex, baud) }
            }
            "disconnect" -> onRig(result) {
                closeRig()
                null
            }
            "getFreq" -> onRig(result) {
                val out = DoubleArray(1)
                check(HamlibNative.getFreq(needOpen(), out), "Reading the frequency")
                out[0]
            }
            "setFreq" -> {
                val hz = call.argument<Double>("hz") ?: 0.0
                onRig(result) {
                    check(HamlibNative.setFreq(needOpen(), hz), "Setting the frequency")
                    null
                }
            }
            "getMode" -> onRig(result) {
                val out = LongArray(2)
                check(HamlibNative.getMode(needOpen(), out), "Reading the mode")
                listOf(out[0], out[1])
            }
            "setMode" -> {
                val mode = (call.argument<Number>("mode") ?: 1).toLong()
                val width = (call.argument<Number>("width") ?: -1).toLong()
                onRig(result) {
                    check(HamlibNative.setMode(needOpen(), mode, width), "Setting the mode")
                    null
                }
            }
            "getPtt" -> onRig(result) {
                val rc = HamlibNative.getPtt(needOpen())
                check(rc, "Reading transmit state")
                rc == 1
            }
            else -> result.notImplemented()
        }
    }

    private fun connect(model: Int, deviceId: Int?, portIndex: Int, baud: Int): Map<String, Any?> {
        if (!load()) throw RigError(loadError ?: "Hamlib not loaded")
        closeRig()
        val rxModes = LongArray(1)
        val info = HamlibNative.modelInfo(model, rxModes) ?: throw RigError("Hamlib doesn't know model $model")
        val (rateMin, rateMax, dataBits, stopBits, parity) = info
        val portType = info[5]
        if (portType == 1 && deviceId == null) throw RigError("Pick the radio's USB serial (CAT) cable")
        val path = if (deviceId != null) "android-usb:$deviceId:$portIndex" else ""
        val rate = if (baud > 0) baud else if (rateMax > 0) rateMax else maxOf(rateMin, 9600)
        val parityName = when (parity) {
            1 -> "Odd"
            2 -> "Even"
            3 -> "Mark"
            4 -> "Space"
            else -> "None"
        }
        val out = LongArray(1)
        check(HamlibNative.open(model, path, rate, dataBits, stopBits, parityName, out), "Opening the radio")
        handle = out[0]
        val names = ArrayList<String>()
        HamlibNative.listModels(names)
        val name = names.firstOrNull { it.startsWith("$model\t") }?.split('\t')?.let { "${it[3]} ${it[4]}" }
        return mapOf(
            "name" to (name ?: "Hamlib model $model"),
            "baud" to rate,
            "rxModes" to rxModes[0],
            "canGetPtt" to (info[8] == 1),
            "canSetMode" to (info[10] == 1),
        )
    }

    private fun usbDevices(): List<Map<String, Any?>> {
        val prober = UsbSerialProber.getDefaultProber()
        return usb.deviceList.values.mapNotNull { d: UsbDevice ->
            val driver = prober.probeDevice(d) ?: return@mapNotNull null
            mapOf(
                "deviceId" to d.deviceId,
                "name" to (d.productName ?: d.deviceName),
                "vendorId" to d.vendorId,
                "productId" to d.productId,
                "ports" to driver.ports.size,
                "driver" to driver.javaClass.simpleName.removeSuffix("SerialDriver"),
                "permission" to usb.hasPermission(d),
            )
        }
    }

    private fun requestUsb(deviceId: Int, result: MethodChannel.Result) {
        val device = usb.deviceList.values.firstOrNull { it.deviceId == deviceId }
        if (device == null) {
            result.error("rig", "That USB device is no longer connected", null)
            return
        }
        if (usb.hasPermission(device)) {
            result.success(true)
            return
        }
        pendingUsb?.success(false)
        pendingUsb = result
        val intent = Intent(ACTION_USB_PERMISSION).setPackage(context.packageName)
        val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
        usb.requestPermission(device, PendingIntent.getBroadcast(context, 0, intent, flags))
    }

    companion object {
        private const val ACTION_USB_PERMISSION = "com.k1jsc.gps_utc_clock.USB_PERMISSION"
    }
}
