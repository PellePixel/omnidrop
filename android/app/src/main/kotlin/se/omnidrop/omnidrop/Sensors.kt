package se.omnidrop.omnidrop

import android.app.Activity
import android.content.Intent
import android.nfc.NdefMessage
import android.nfc.NfcAdapter
import android.nfc.Tag
import android.nfc.tech.Ndef
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import com.google.mlkit.vision.documentscanner.GmsDocumentScannerOptions
import com.google.mlkit.vision.documentscanner.GmsDocumentScanning
import com.google.mlkit.vision.documentscanner.GmsDocumentScanningResult
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.charset.Charset

/**
 * The phone's sensors for the computers: scan a document with the camera,
 * read an NFC tag, and confirm with the fingerprint (or the phone's lock).
 * Channel "omnidrop/sensors".
 */
class Sensors(private val activity: FragmentActivity) {
    private var scanResult: MethodChannel.Result? = null
    private var nfcResult: MethodChannel.Result? = null
    private val main = Handler(Looper.getMainLooper())

    fun handle(method: String, args: Map<String, Any?>, result: MethodChannel.Result) {
        when (method) {
            "has" -> result.success(
                mapOf(
                    "scan" to true,
                    "nfc" to (NfcAdapter.getDefaultAdapter(activity)?.isEnabled == true),
                    "nfcHardware" to (NfcAdapter.getDefaultAdapter(activity) != null),
                    "biometric" to (BiometricManager.from(activity).canAuthenticate(AUTH) ==
                        BiometricManager.BIOMETRIC_SUCCESS),
                ),
            )
            "scanDocument" -> scan(result)
            "readNfc" -> readNfc((args["timeout"] as? Int) ?: 30, result)
            "cancelNfc" -> {
                stopNfc()
                nfcResult?.success(null)
                nfcResult = null
                result.success(null)
            }
            "confirm" -> confirm(
                args["title"] as? String ?: "OmniDrop",
                args["subtitle"] as? String ?: "",
                result,
            )
            else -> result.notImplemented()
        }
    }

    // ---------------------------------------------------------------- scan

    /** Google's document scanner: finds the edges, straightens, and gives a
     *  PDF plus one JPEG per page. Returns their paths (null: cancelled). */
    private fun scan(result: MethodChannel.Result) {
        if (scanResult != null) return result.error("busy", "skannar redan", null)
        val options = GmsDocumentScannerOptions.Builder()
            .setGalleryImportAllowed(true)
            .setPageLimit(30)
            .setResultFormats(
                GmsDocumentScannerOptions.RESULT_FORMAT_PDF,
                GmsDocumentScannerOptions.RESULT_FORMAT_JPEG,
            )
            .setScannerMode(GmsDocumentScannerOptions.SCANNER_MODE_FULL)
            .build()
        scanResult = result
        GmsDocumentScanning.getClient(options).getStartScanIntent(activity)
            .addOnSuccessListener { sender ->
                activity.startIntentSenderForResult(sender, SCAN_REQUEST, null, 0, 0, 0)
            }
            .addOnFailureListener { e ->
                scanResult = null
                result.error("scan", e.message, null)
            }
    }

    /** From MainActivity.onActivityResult. */
    fun onActivityResult(request: Int, code: Int, data: Intent?): Boolean {
        if (request != SCAN_REQUEST) return false
        val r = scanResult ?: return true
        scanResult = null
        if (code != Activity.RESULT_OK) {
            r.success(null)
            return true
        }
        val scan = GmsDocumentScanningResult.fromActivityResultIntent(data)
        Thread {
            try {
                val dir = File(activity.cacheDir, "scans").apply { mkdirs() }
                val stamp = java.text.SimpleDateFormat("yyyy-MM-dd HH.mm.ss", java.util.Locale.ROOT)
                    .format(java.util.Date())
                val out = mutableListOf<String>()
                scan?.pdf?.let { pdf ->
                    val f = File(dir, "Skanning $stamp.pdf")
                    activity.contentResolver.openInputStream(pdf.uri)?.use { i ->
                        f.outputStream().use { i.copyTo(it) }
                    }
                    out.add(f.path)
                }
                main.post { r.success(out) }
            } catch (e: Exception) {
                main.post { r.error("scan", e.message, null) }
            }
        }.start()
        return true
    }

    // ----------------------------------------------------------------- NFC

    /** Waits for a tag held to the phone: its id and NDEF records (text,
     *  links, anything else as hex). Null: cancelled or nothing in time. */
    private fun readNfc(timeout: Int, result: MethodChannel.Result) {
        val nfc = NfcAdapter.getDefaultAdapter(activity)
            ?: return result.error("nfc", "telefonen saknar NFC", null)
        if (!nfc.isEnabled) return result.error("nfcoff", "NFC är avstängt", null)
        nfcResult?.success(null)
        nfcResult = result
        val flags = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
            NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V or
            NfcAdapter.FLAG_READER_NO_PLATFORM_SOUNDS
        nfc.enableReaderMode(activity, { tag -> onTag(tag) }, flags, Bundle())
        main.postDelayed({
            if (nfcResult === result) {
                stopNfc()
                nfcResult = null
                result.success(null)
            }
        }, timeout * 1000L)
    }

    private fun onTag(tag: Tag) {
        val records = mutableListOf<Map<String, String>>()
        try {
            Ndef.get(tag)?.let { ndef ->
                ndef.connect()
                val msg: NdefMessage? = ndef.cachedNdefMessage ?: ndef.ndefMessage
                ndef.close()
                msg?.records?.forEach { r ->
                    val uri = r.toUri()
                    when {
                        uri != null -> records.add(mapOf("type" to "uri", "value" to uri.toString()))
                        r.tnf == android.nfc.NdefRecord.TNF_WELL_KNOWN &&
                            r.type.contentEquals(android.nfc.NdefRecord.RTD_TEXT) -> {
                            val p = r.payload
                            val utf16 = (p[0].toInt() and 0x80) != 0
                            val lang = p[0].toInt() and 0x3F
                            val text = String(
                                p, 1 + lang, p.size - 1 - lang,
                                if (utf16) Charsets.UTF_16 else Charsets.UTF_8,
                            )
                            records.add(mapOf("type" to "text", "value" to text))
                        }
                        else -> records.add(
                            mapOf(
                                "type" to String(r.type, Charset.forName("US-ASCII")),
                                "value" to r.payload.joinToString("") { "%02x".format(it) },
                            ),
                        )
                    }
                }
            }
        } catch (e: Exception) {
            // a tag without NDEF: just its id
        }
        val id = tag.id.joinToString(":") { "%02X".format(it) }
        val techs = tag.techList.map { it.substringAfterLast('.') }
        main.post {
            stopNfc()
            nfcResult?.success(mapOf("id" to id, "techs" to techs, "records" to records))
            nfcResult = null
        }
    }

    private fun stopNfc() {
        try {
            NfcAdapter.getDefaultAdapter(activity)?.disableReaderMode(activity)
        } catch (e: Exception) {
        }
    }

    // ----------------------------------------------------------- biometric

    /** The fingerprint (or face, or the phone's PIN): true when the owner
     *  confirmed, false when cancelled or failed. */
    private fun confirm(title: String, subtitle: String, result: MethodChannel.Result) {
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(AUTH)
            .build()
        var done = false
        fun finish(ok: Boolean) {
            if (done) return
            done = true
            result.success(ok)
        }
        val prompt = BiometricPrompt(
            activity,
            ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) =
                    finish(true)

                override fun onAuthenticationError(code: Int, msg: CharSequence) = finish(false)
            },
        )
        prompt.authenticate(info)
    }

    companion object {
        private const val SCAN_REQUEST = 0x5CA7
        private val AUTH = if (Build.VERSION.SDK_INT >= 30) {
            BiometricManager.Authenticators.BIOMETRIC_STRONG or
                BiometricManager.Authenticators.DEVICE_CREDENTIAL
        } else {
            BiometricManager.Authenticators.BIOMETRIC_WEAK or
                BiometricManager.Authenticators.DEVICE_CREDENTIAL
        }
    }
}
