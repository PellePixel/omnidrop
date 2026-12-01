package se.omnidrop.omnidrop

import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "omnidrop/clipboard")
            .setMethodCallHandler { call, result ->
                if (call.method != "filePaths") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // Clipboard must be read on the main thread while focused.
                val uris = clipboardUris()
                // Copying can take a while for big files: do it off the UI thread.
                Thread {
                    val paths = uris.mapNotNull {
                        try {
                            toLocalPath(it)
                        } catch (e: Exception) {
                            null
                        }
                    }
                    runOnUiThread { result.success(paths) }
                }.start()
            }
    }

    private fun clipboardUris(): List<Uri> {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = cm.primaryClip ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }

    /** file:// is used as-is; content:// is streamed into the cache. */
    private fun toLocalPath(uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        if (uri.scheme != "content") return null
        val name = displayName(uri) ?: "fil"
        val dir = File(cacheDir, "paste/${System.nanoTime()}").apply { mkdirs() }
        val out = File(dir, name.replace('/', '_'))
        contentResolver.openInputStream(uri)?.use { input ->
            out.outputStream().use { input.copyTo(it, 1 shl 20) }
        } ?: return null
        return out.absolutePath
    }

    private fun displayName(uri: Uri): String? =
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
}
