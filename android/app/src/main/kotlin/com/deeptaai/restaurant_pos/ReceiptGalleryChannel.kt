package com.deeptaai.restaurant_pos

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/**
 * Copies a receipt image into the phone's shared Pictures/Lekka folder.
 *
 * The "Save to a file" printer used to leave receipts only in the app's
 * private folder (Android/data/...), which Gallery never shows and most file
 * managers cannot open on Android 11 and later. Pictures/Lekka shows up in
 * Gallery as its own album and in every file manager.
 *
 *   Android 10+ (API 29): MediaStore, no permission needed for our own files.
 *   Android 9 and older:  the public Pictures folder, which needs
 *                         WRITE_EXTERNAL_STORAGE. If it is missing this
 *                         replies "permission" and Dart asks for it.
 */
class ReceiptGalleryChannel(
    messenger: BinaryMessenger,
    private val context: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "lekka/receipt_gallery"
        private const val ALBUM = "Lekka"
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "savePng") {
            result.notImplemented()
            return
        }
        val name = call.argument<String>("name").orEmpty()
        val bytes = call.argument<ByteArray>("bytes")
        if (name.isEmpty() || bytes == null) {
            result.success(reply(false, error = "no name or no data"))
            return
        }
        worker.execute {
            val r = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) saveMediaStore(name, bytes)
                else saveLegacy(name, bytes)
            } catch (e: Exception) {
                reply(false, error = "${e.javaClass.simpleName}: ${e.message}")
            }
            main.post { result.success(r) }
        }
    }

    private fun saveMediaStore(name: String, bytes: ByteArray): Map<String, Any> {
        val resolver = context.contentResolver
        val relative = "${Environment.DIRECTORY_PICTURES}/$ALBUM"
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
            put(MediaStore.Images.Media.RELATIVE_PATH, relative)
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values)
            ?: return reply(false, error = "MediaStore refused the file")

        try {
            resolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw IllegalStateException("could not open $uri")
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        // Android may have renamed it ("x (1).png") if a reprint used the same
        // name, but the folder is what the owner needs to know.
        return reply(true, location = "$relative/$name")
    }

    @Suppress("DEPRECATION")
    private fun saveLegacy(name: String, bytes: ByteArray): Map<String, Any> {
        // checkPermission, not checkSelfPermission: the latter is API 23+ and
        // this branch also runs on Android 5 and 6.
        val granted = context.checkPermission(
            Manifest.permission.WRITE_EXTERNAL_STORAGE,
            Process.myPid(),
            Process.myUid(),
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) return reply(false, error = "permission")

        val dir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
            ALBUM,
        )
        if (!dir.exists() && !dir.mkdirs()) {
            return reply(false, error = "could not create ${dir.path}")
        }
        val file = File(dir, name)
        file.writeBytes(bytes)
        // Without a scan, Gallery does not see the file until the next reboot.
        MediaScannerConnection.scanFile(context, arrayOf(file.path), arrayOf("image/png"), null)
        return reply(true, location = "${Environment.DIRECTORY_PICTURES}/$ALBUM/$name")
    }

    private fun reply(ok: Boolean, location: String = "", error: String = ""): Map<String, Any> =
        mapOf("ok" to ok, "location" to location, "error" to error)
}
