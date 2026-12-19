package com.deeptaai.restaurant_pos

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothSocket
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Sends one print job to a Bluetooth Classic (SPP) printer, paced.
 *
 * Why this exists instead of print_bluetooth_thermal's writeBytes:
 *   - That plugin pushes the whole job as fast as the socket takes it. Cheap
 *     58 mm printers (Caysn and similar) have a small receive buffer and drop
 *     the link when it overflows, which showed up as "the printer stopped
 *     responding part way through".
 *   - It prepends a '\n' to every write, so a job cannot be split into paced
 *     chunks through it without corrupting the raster data.
 *   - It writes on the UI thread and never reads the socket, while some
 *     printers keep sending status bytes back.
 *
 * Each job opens a fresh connection, drains whatever the printer sends back,
 * writes in small chunks with a pause between them, lingers briefly so the
 * last chunk leaves the phone, and closes. A fresh connection per job costs a
 * second or two but avoids trusting a link that died while the printer slept.
 */
class SppPrintChannel(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "lekka/bt_spp"
        private const val TAG = "LekkaSpp"
        private val SPP_UUID: UUID = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB")
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var current: BluetoothSocket? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "print" -> {
                val address = call.argument<String>("address").orEmpty()
                val bytes = call.argument<ByteArray>("bytes")
                val chunkSize = call.argument<Int>("chunkSize") ?: 512
                val chunkDelayMs = (call.argument<Int>("chunkDelayMs") ?: 30).toLong()
                val lingerMs = (call.argument<Int>("lingerMs") ?: 600).toLong()
                if (address.isEmpty() || bytes == null) {
                    result.success(outcome(false, "connect", "no address or no data"))
                    return
                }
                worker.execute {
                    val r = runJob(address, bytes, chunkSize.coerceAtLeast(1), chunkDelayMs, lingerMs)
                    main.post { result.success(r) }
                }
            }
            "abort" -> {
                // Closing the socket unblocks a hung connect() or write() on
                // the worker thread, which then reports its own failure.
                closeQuietly(current)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun runJob(
        address: String,
        bytes: ByteArray,
        chunkSize: Int,
        chunkDelayMs: Long,
        lingerMs: Long,
    ): Map<String, Any> {
        val adapter = BluetoothAdapter.getDefaultAdapter()
            ?: return outcome(false, "connect", "no Bluetooth adapter")
        if (!adapter.isEnabled) return outcome(false, "connect", "Bluetooth is off")

        val socket = try {
            connect(adapter, address)
        } catch (e: Exception) {
            return outcome(false, "connect", "${e.javaClass.simpleName}: ${e.message}")
        }
        current = socket

        try {
            startDrain(socket)
            val out = socket.outputStream
            var offset = 0
            while (offset < bytes.size) {
                val n = minOf(chunkSize, bytes.size - offset)
                out.write(bytes, offset, n)
                out.flush()
                offset += n
                if (offset < bytes.size && chunkDelayMs > 0) Thread.sleep(chunkDelayMs)
            }
            // Closing straight after the last write can discard data still in
            // the phone's Bluetooth stack. A short wait lets it go out.
            if (lingerMs > 0) Thread.sleep(lingerMs)
            return outcome(true, "done", "sent ${bytes.size} bytes")
        } catch (e: Exception) {
            return outcome(false, "write", "${e.javaClass.simpleName}: ${e.message}")
        } finally {
            current = null
            closeQuietly(socket)
        }
    }

    /** Secure RFCOMM first; some printers only accept the insecure variant. */
    @Throws(IOException::class)
    private fun connect(adapter: BluetoothAdapter, address: String): BluetoothSocket {
        val device = adapter.getRemoteDevice(address)
        try {
            adapter.cancelDiscovery()
        } catch (_: SecurityException) {
            // Needs BLUETOOTH_SCAN on Android 12+. Discovery is rarely running
            // anyway, and connecting works without cancelling it.
        }

        val secure = device.createRfcommSocketToServiceRecord(SPP_UUID)
        current = secure
        try {
            secure.connect()
            return secure
        } catch (first: IOException) {
            closeQuietly(secure)
            val insecure = device.createInsecureRfcommSocketToServiceRecord(SPP_UUID)
            current = insecure
            try {
                insecure.connect()
                return insecure
            } catch (second: IOException) {
                closeQuietly(insecure)
                second.addSuppressed(first)
                throw second
            }
        }
    }

    /** Reads and discards what the printer sends back until the socket closes. */
    private fun startDrain(socket: BluetoothSocket) {
        Thread {
            val buf = ByteArray(256)
            try {
                val input = socket.inputStream
                while (input.read(buf) >= 0) {
                    // Discard. Status replies are not interpreted yet.
                }
            } catch (_: IOException) {
                // Socket closed: the job is over.
            }
        }.apply { isDaemon = true; name = "spp-drain" }.start()
    }

    private fun closeQuietly(socket: BluetoothSocket?) {
        try {
            socket?.close()
        } catch (_: IOException) {
        }
    }

    private fun outcome(ok: Boolean, stage: String, detail: String): Map<String, Any> {
        if (ok) Log.i(TAG, "$stage: $detail") else Log.w(TAG, "failed at $stage: $detail")
        return mapOf("ok" to ok, "stage" to stage, "detail" to detail)
    }
}
