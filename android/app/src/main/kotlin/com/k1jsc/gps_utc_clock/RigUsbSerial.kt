package com.k1jsc.gps_utc_clock

import android.hardware.usb.UsbManager
import com.hoho.android.usbserial.driver.UsbSerialPort
import com.hoho.android.usbserial.driver.UsbSerialProber
import java.io.IOException

/**
 * The USB serial (CAT) adapter lent to Hamlib (see cpp/rig-hamlib.c). The
 * patched Hamlib calls these static methods for its
 * "android-usb:<deviceId>:<portIndex>" serial path: read and write from its
 * bridge threads, open and close from the rig thread.
 *
 * Returns follow hamlib/rpt_usb_serial.h: >= 0 success (bytes moved, 0 = read
 * timed out), < 0 failure, [EGONE] once the adapter was unplugged.
 */
object RigUsbSerial {
    private const val EGONE = -2
    private const val EFAIL = -1

    @Volatile var usbManager: UsbManager? = null
    @Volatile private var port: UsbSerialPort? = null
    @Volatile private var gone = false
    private val lock = Any()

    /** The adapter was unplugged: fail every further read and write at once. */
    fun markGone() {
        gone = true
    }

    @JvmStatic fun isReady(): Int = if (usbManager != null) 1 else 0

    @JvmStatic fun open(deviceId: Int, portIndex: Int, baudRate: Int, dataBits: Int, stopBits: Int, parity: Int): Int {
        synchronized(lock) {
            val manager = usbManager ?: return EFAIL
            if (port != null) return EFAIL
            val device = manager.deviceList.values.firstOrNull { it.deviceId == deviceId } ?: return EGONE
            if (!manager.hasPermission(device)) return EFAIL
            val driver = UsbSerialProber.getDefaultProber().probeDevice(device) ?: return EFAIL
            if (portIndex < 0 || portIndex >= driver.ports.size) return EFAIL
            val connection = manager.openDevice(device) ?: return EFAIL
            val p = driver.ports[portIndex]
            try {
                p.open(connection)
                // Hamlib's serial_parity_e has the same order (none, odd, even, mark, space)
                p.setParameters(
                    baudRate, dataBits,
                    if (stopBits == 2) UsbSerialPort.STOPBITS_2 else UsbSerialPort.STOPBITS_1, parity,
                )
                // Some adapters raise DTR/RTS on open; on many interfaces that keys the radio
                try {
                    p.dtr = false
                    p.rts = false
                } catch (_: UnsupportedOperationException) {
                }
            } catch (e: Exception) {
                try {
                    p.close()
                } catch (_: IOException) {
                }
                return EFAIL
            }
            gone = false
            port = p
            return 0
        }
    }

    @JvmStatic fun read(buffer: ByteArray, length: Int, timeoutMs: Int): Int {
        val p = port
        if (p == null || gone) return EGONE
        return try {
            // a timeout of 0 means "forever" to the USB library: never block Hamlib like that
            maxOf(p.read(buffer, maxOf(timeoutMs, 20)), 0)
        } catch (e: IOException) {
            if (gone || !p.isOpen) EGONE else EFAIL
        }
    }

    @JvmStatic fun write(buffer: ByteArray, length: Int, timeoutMs: Int): Int {
        val p = port
        if (p == null || gone) return EGONE
        return try {
            p.write(if (buffer.size == length) buffer else buffer.copyOf(length), maxOf(timeoutMs, 500))
            length
        } catch (e: IOException) {
            if (gone || !p.isOpen) EGONE else EFAIL
        }
    }

    private inline fun control(action: (UsbSerialPort) -> Unit): Int {
        val p = port ?: return EGONE
        return try {
            action(p)
            0
        } catch (_: UnsupportedOperationException) {
            0
        } catch (_: IOException) {
            if (gone) EGONE else EFAIL
        }
    }

    // Receive only: RTS and DTR key the transmitter on many interfaces, so they
    // are only ever held low. A request to raise them is ignored, whatever asks.
    @JvmStatic fun setRts(@Suppress("UNUSED_PARAMETER") state: Int): Int = control { it.rts = false }
    @JvmStatic fun setDtr(@Suppress("UNUSED_PARAMETER") state: Int): Int = control { it.dtr = false }
    @JvmStatic fun flush(): Int = control { it.purgeHwBuffers(true, true) }

    @JvmStatic fun close(): Int {
        synchronized(lock) {
            val p = port
            port = null
            try {
                p?.close()
            } catch (_: IOException) {
            }
            return 0
        }
    }
}
