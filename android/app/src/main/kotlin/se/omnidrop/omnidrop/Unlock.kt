package se.omnidrop.omnidrop

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * "Lås upp med telefonen" (protocol: windows/runner/unlock_crypto.h). Keeps
 * each computer's key K encrypted under an Android Keystore key that only
 * works right after the owner's fingerprint (or the phone's PIN), and
 * answers that computer's sign-in screen with K, encrypted for that one
 * request.
 */
class Unlock(private val activity: FragmentActivity) {
    companion object {
        fun computers(c: Context) = c.getSharedPreferences("omnidrop-unlock", Context.MODE_PRIVATE)
            .all.keys.count { it.startsWith("pc.") }

        /** The name of the computer asking, or null when [request] isn't
         *  from one we hold a key for (it alone has rk). */
        fun nameIfGenuine(c: Context, request: String): String? = try {
            val r = JSONObject(request)
            val pc = r.getString("pc")
            val o = c.getSharedPreferences("omnidrop-unlock", Context.MODE_PRIVATE)
                .getString("pc.$pc", null)?.let { JSONObject(it) }
            if (o == null || r.optString("t") != "unlock?") null else {
                val mac = Mac.getInstance("HmacSHA256")
                mac.init(SecretKeySpec(Base64.decode(o.getString("rk"), Base64.DEFAULT), "HmacSHA256"))
                val want = mac.doFinal("unlock?|$pc|${r.getString("n")}|${r.getString("e")}".toByteArray())
                if (MessageDigest.isEqual(want, Base64.decode(r.getString("m"), Base64.DEFAULT))) {
                    o.optString("name", "datorn")
                } else null
            }
        } catch (e: Exception) {
            null
        }
    }

    private val prefs = activity.getSharedPreferences("omnidrop-unlock", Context.MODE_PRIVATE)

    fun handle(method: String, args: Map<String, Any?>, result: MethodChannel.Result) {
        when (method) {
            "store" -> store(
                args["pc"] as String, args["name"] as String,
                args["k"] as String, args["rk"] as String, result,
            )
            "list" -> result.success(
                prefs.all.keys.filter { it.startsWith("pc.") }.map {
                    val o = JSONObject(prefs.getString(it, "{}")!!)
                    mapOf("pc" to it.removePrefix("pc."), "name" to o.optString("name"))
                },
            )
            "remove" -> {
                val pc = args["pc"] as String
                prefs.edit().remove("pc.$pc").apply()
                UnlockService.update(activity)
                try {
                    KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                        .deleteEntry(alias(pc))
                } catch (e: Exception) {
                }
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun alias(pc: String) = "omnidrop-unlock-$pc"

    private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.NO_WRAP)
    private fun unb64(s: String) = Base64.decode(s, Base64.DEFAULT)

    /** A new Keystore key for [pc]: usable only right after the owner. */
    private fun newKey(pc: String): SecretKey {
        val spec = KeyGenParameterSpec.Builder(
            alias(pc),
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
            .apply {
                if (Build.VERSION.SDK_INT >= 30) {
                    setUserAuthenticationParameters(
                        0,
                        KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL,
                    )
                }
            }
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply { init(spec) }
            .generateKey()
    }

    private fun prompt(
        title: String,
        subtitle: String,
        cipher: Cipher,
        done: (Cipher?) -> Unit,
    ) {
        val b = BiometricPrompt.PromptInfo.Builder().setTitle(title).setSubtitle(subtitle)
        if (Build.VERSION.SDK_INT >= 30) {
            b.setAllowedAuthenticators(
                BiometricManager.Authenticators.BIOMETRIC_STRONG or
                    BiometricManager.Authenticators.DEVICE_CREDENTIAL,
            )
        } else {
            b.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            b.setNegativeButtonText("Avbryt")
        }
        var finished = false
        val p = BiometricPrompt(
            activity,
            ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                    if (finished) return
                    finished = true
                    done(r.cryptoObject?.cipher)
                }

                override fun onAuthenticationError(code: Int, msg: CharSequence) {
                    if (finished) return
                    finished = true
                    done(null)
                }
            },
        )
        p.authenticate(b.build(), BiometricPrompt.CryptoObject(cipher))
    }

    /** Setup from computer [pc]: keeps its K behind the owner's finger. */
    private fun store(pc: String, name: String, k: String, rk: String, result: MethodChannel.Result) {
        try {
            val key = newKey(pc)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            prompt("Lås upp $name med telefonen?", "Bekräfta för att spara nyckeln", cipher) { c ->
                if (c == null) return@prompt result.success(false)
                try {
                    val sealed = c.doFinal(unb64(k))
                    val o = JSONObject()
                        .put("name", name)
                        .put("rk", rk)
                        .put("iv", b64(c.iv))
                        .put("k", b64(sealed))
                    prefs.edit().putString("pc.$pc", o.toString()).apply()
                    UnlockService.update(activity)
                    UnlockService.askPermissions(activity)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("unlock", e.message, null)
                }
            }
        } catch (e: Exception) {
            result.error("unlock", e.message, null)
        }
    }

    /** A sign-in screen asks: the answer to send back (null: not ours / bad). */
    fun answer(request: String, done: (String?) -> Unit) {
        try {
            val r = JSONObject(request)
            val pc = r.getString("pc")
            val stored = prefs.getString("pc.$pc", null) ?: return done(null)
            val o = JSONObject(stored)
            val n64 = r.getString("n")
            val e64 = r.getString("e")
            if (nameIfGenuine(activity, request) == null) return done(null)
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val key = ks.getKey(alias(pc), null) as? SecretKey
                ?: return done(declined(n64))
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, unb64(o.getString("iv"))))
            prompt("Lås upp ${o.optString("name")}?", "Bekräfta med fingret", cipher) { c ->
                if (c == null) return@prompt done(declined(n64))
                try {
                    val k = c.doFinal(unb64(o.getString("k")))
                    done(sealFor(pc, n64, unb64(n64), unb64(e64), k))
                    k.fill(0)
                } catch (e: Exception) {
                    done(declined(n64))
                }
            }
        } catch (e: Exception) {
            done(null)
        }
    }

    private fun declined(n64: String) =
        JSONObject().put("t", "unlock").put("v", 1).put("n", n64).put("ok", false).toString()

    /** K for that one request: ECDH with its one-time key, AES-256-GCM. */
    private fun sealFor(pc: String, n64: String, nonce: ByteArray, peer: ByteArray, k: ByteArray): String {
        val gen = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }
        val mine = gen.generateKeyPair()
        val params = (mine.public as ECPublicKey).params
        require(peer.size == 65 && peer[0] == 4.toByte())
        val x = BigInteger(1, peer.copyOfRange(1, 33))
        val y = BigInteger(1, peer.copyOfRange(33, 65))
        val theirs = KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), params))
        val ka = KeyAgreement.getInstance("ECDH").apply {
            init(mine.private)
            doPhase(theirs, true)
        }
        val secret = ka.generateSecret()
        val aesKey = MessageDigest.getInstance("SHA-256").digest(secret + nonce)
        secret.fill(0)
        val iv = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aesKey, "AES"), GCMParameterSpec(128, iv))
        cipher.updateAAD("omnidrop-unlock|$pc|$n64".toByteArray())
        val ct = cipher.doFinal(k)
        aesKey.fill(0)
        val pub = mine.public as ECPublicKey
        val px = pub.w.affineX.toByteArray().let { fixed(it) }
        val py = pub.w.affineY.toByteArray().let { fixed(it) }
        val e = byteArrayOf(4) + px + py
        return JSONObject()
            .put("t", "unlock").put("v", 1).put("n", n64)
            .put("e", b64(e)).put("c", b64(iv + ct))
            .toString()
    }

    /** A coordinate as exactly 32 bytes. */
    private fun fixed(b: ByteArray): ByteArray = when {
        b.size == 32 -> b
        b.size > 32 -> b.copyOfRange(b.size - 32, b.size)
        else -> ByteArray(32 - b.size) + b
    }
}
