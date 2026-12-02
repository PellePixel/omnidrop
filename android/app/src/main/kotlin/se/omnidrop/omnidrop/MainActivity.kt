package se.omnidrop.omnidrop

import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.core.content.FileProvider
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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "omnidrop/update")
            .setMethodCallHandler { call, result ->
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                if (path == null) {
                    result.error("arg", "path saknas", null)
                    return@setMethodCallHandler
                }
                result.success(installApk(File(path)))
            }
    }

    /** Opens the system installer for a downloaded update (Android always
     *  asks the user). First time: asks to allow installs from OmniDrop. */
    private fun installApk(apk: File): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            return false
        }
        val uri = FileProvider.getUriForFile(this, "$packageName.updates", apk)
        startActivity(
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        return true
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
