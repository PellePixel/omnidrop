package se.omnidrop.omnidrop

import android.Manifest
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterFragmentActivity() {
    private val sensors by lazy { Sensors(this) }
    private val unlock by lazy { Unlock(this) }

    private var netChannel: MethodChannel? = null
    private var hotspot: WifiManager.LocalOnlyHotspotReservation? = null
    private var pendingHotspot: MethodChannel.Result? = null
    private var boundWifi: Network? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        netChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "omnidrop/net").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "startHotspot" -> startHotspot(result)
                    "keepScreenOn" -> {
                        // While this phone is another computer's screen.
                        if (call.argument<Boolean>("on") == true) {
                            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    "stopHotspot" -> {
                        stopHotspot()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        preferLocalWifi()
        UnlockService.update(this)
        // Camera (document scanner), NFC and fingerprint for the computers.
        // Unlocking a computer's sign-in screen with the fingerprint.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "omnidrop/unlock")
            .setMethodCallHandler { call, result ->
                @Suppress("UNCHECKED_CAST")
                val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
                unlock.handle(call.method, args, result)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "omnidrop/sensors")
            .setMethodCallHandler { call, result ->
                @Suppress("UNCHECKED_CAST")
                val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
                sensors.handle(call.method, args, result)
            }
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

    // ------------------------------------------------ own network (no router)

    private val hotspotPermission: String
        get() = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES
        else Manifest.permission.ACCESS_FINE_LOCATION

    private fun startHotspot(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.error("old", "Kräver Android 8 eller senare.", null)
            return
        }
        hotspot?.let {
            result.success(hotspotInfo(it))
            return
        }
        if (pendingHotspot != null) {
            result.error("busy", "Startar redan.", null)
            return
        }
        pendingHotspot = result
        if (checkSelfPermission(hotspotPermission) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(hotspotPermission), REQ_HOTSPOT)
            return
        }
        doStartHotspot()
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, perms, grants)
        if (code != REQ_HOTSPOT) return
        if (grants.isNotEmpty() && grants[0] == PackageManager.PERMISSION_GRANTED) {
            doStartHotspot()
        } else {
            finishHotspot(error = if (Build.VERSION.SDK_INT >= 33)
                "OmniDrop behöver behörigheten Enheter i närheten för att skapa ett nätverk."
            else "OmniDrop behöver behörigheten Plats för att skapa ett nätverk (krav i Android).")
        }
    }

    private fun doStartHotspot() {
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        try {
            wifi.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
                override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                    hotspot = reservation
                    if (boundWifi != null) {
                        getSystemService(ConnectivityManager::class.java)?.bindProcessToNetwork(null)
                        boundWifi = null
                        netChannel?.invokeMethod("networkChanged", null)
                    }
                    finishHotspot(info = hotspotInfo(reservation))
                }

                override fun onStopped() {
                    hotspot = null
                    netChannel?.invokeMethod("hotspotStopped", null)
                }

                override fun onFailed(reason: Int) {
                    finishHotspot(error = when (reason) {
                        ERROR_INCOMPATIBLE_MODE ->
                            "Stäng av den vanliga surfzonen (hotspot) först och försök igen."
                        ERROR_TETHERING_DISALLOWED -> "Telefonen tillåter inte egna nätverk."
                        ERROR_NO_CHANNEL -> "Hittade ingen ledig wifi-kanal. Försök igen."
                        else -> "Kunde inte starta nätverket. Slå på wifi och försök igen."
                    })
                }
            }, Handler(Looper.getMainLooper()))
        } catch (e: Exception) {
            // SecurityException: location off (Android 12 and older);
            // IllegalStateException: a request is already running.
            finishHotspot(error = if (e is SecurityException)
                "Slå på Plats i snabbinställningarna och försök igen."
            else (e.message ?: "Kunde inte starta nätverket."))
        }
    }

    private fun finishHotspot(info: Map<String, Any?>? = null, error: String? = null) {
        val r = pendingHotspot ?: return
        pendingHotspot = null
        if (info != null) r.success(info) else r.error("hotspot", error, null)
    }

    private fun stopHotspot() {
        hotspot?.close()
        hotspot = null
    }

    @Suppress("DEPRECATION")
    private fun hotspotInfo(r: WifiManager.LocalOnlyHotspotReservation): Map<String, Any?> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val c = r.softApConfiguration
            return mapOf(
                "ssid" to c.ssid,
                "password" to c.passphrase,
                // WPA3-only networks can't be joined by older computers.
                "wpa3Only" to (c.securityType == SoftApConfiguration.SECURITY_TYPE_WPA3_SAE),
            )
        }
        val c = r.wifiConfiguration
        return mapOf("ssid" to c?.SSID, "password" to c?.preSharedKey, "wpa3Only" to false)
    }

    override fun onStart() {
        super.onStart()
        visible = true
        if (Unlock.computers(this) > 0) UnlockService.askPermissions(this)
    }

    override fun onStop() {
        visible = false
        super.onStop()
    }

    override fun onDestroy() {
        stopHotspot()
        val cm = getSystemService(ConnectivityManager::class.java)
        wifiCallback?.let { cb ->
            try {
                cm?.unregisterNetworkCallback(cb)
            } catch (_: Exception) {
            }
        }
        wifiCallback = null
        if (boundWifi != null) cm?.bindProcessToNetwork(null)
        boundWifi = null
        super.onDestroy()
    }

    /** On a Wi-Fi without internet (another device's own network) Android
     *  sends traffic over mobile data instead, so the other devices can't be
     *  reached. Bind the app to such a Wi-Fi while connected to it. */
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null
    private val unvalidatedSince = HashMap<Network, Long>()

    private fun preferLocalWifi() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val req = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        val main = Handler(Looper.getMainLooper())
        fun bind(n: Network?) {
            if (boundWifi == n) return
            if (cm.bindProcessToNetwork(n)) {
                boundWifi = n
                // Sockets made before keep the old route: Dart makes new ones.
                main.post { netChannel?.invokeMethod("networkChanged", null) }
            }
        }
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(n: Network, caps: NetworkCapabilities) {
                val online = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                if (online) {
                    unvalidatedSince.remove(n)
                    if (boundWifi == n) bind(null)
                    return
                }
                // Only a Wi-Fi that stays without internet (another device's
                // own network), not every Wi-Fi in its first seconds; never
                // while we host our own network (its clients are reached
                // through another route); and only if Android sends traffic
                // elsewhere (mobile data) instead.
                val since = unvalidatedSince.getOrPut(n) { System.currentTimeMillis() }
                main.postDelayed({
                    val still = cm.getNetworkCapabilities(n)
                        ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == false
                    if (still && hotspot == null && cm.activeNetwork != n &&
                        System.currentTimeMillis() - since >= 8000) {
                        bind(n)
                    }
                }, 8500)
            }

            override fun onLost(n: Network) {
                unvalidatedSince.remove(n)
                if (boundWifi == n) bind(null)
            }
        }
        cm.registerNetworkCallback(req, cb)
        wifiCallback = cb
    }

    companion object {
        private const val REQ_HOTSPOT = 4782

        /** Someone is looking at OmniDrop: it may open a question itself. */
        var visible = false
            private set
    }

    @Deprecated("Activity results for the document scanner")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!sensors.onActivityResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }
}
