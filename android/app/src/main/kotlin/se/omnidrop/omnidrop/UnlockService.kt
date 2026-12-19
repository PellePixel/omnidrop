package se.omnidrop.omnidrop

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.app.NotificationCompat
import androidx.fragment.app.FragmentActivity
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.SocketAddress

/**
 * Hears the computers' sign-in screens (UDP, windows/runner/unlock_crypto.h)
 * as long as this phone holds a key for one, and puts the question up: by
 * itself when OmniDrop is open or the phone is locked, else as a
 * notification at the top. Nothing is answered without the fingerprint.
 */
class UnlockService : Service() {
    private var socket: DatagramSocket? = null
    private var multicast: WifiManager.MulticastLock? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            channels()
            val n = NotificationCompat.Builder(this, QUIET)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("Redo att låsa upp datorn")
                .setContentIntent(openApp())
                .setOngoing(true)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .build()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(1, n)
            }
        } catch (e: Exception) {
            stopSelf() // not allowed right now: next time the app opens
            return START_NOT_STICKY
        }
        instance = this
        if (socket == null) listen()
        return START_STICKY
    }

    override fun onDestroy() {
        instance = null
        socket?.close()
        socket = null
        multicast?.let { if (it.isHeld) it.release() }
        super.onDestroy()
    }

    private fun listen() {
        // Without it a sleeping phone drops what is sent to everyone, which
        // is how a computer finds the phone when its address has changed.
        multicast = (applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
            ?.createMulticastLock("omnidrop-unlock")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        val s = try {
            DatagramSocket(null).apply {
                reuseAddress = true
                broadcast = true
                bind(InetSocketAddress(PORT))
            }
        } catch (e: Exception) {
            return
        }
        socket = s
        Thread {
            val buf = ByteArray(4096)
            while (!s.isClosed) {
                val p = DatagramPacket(buf, buf.size)
                try {
                    s.receive(p)
                } catch (e: Exception) {
                    if (s.isClosed) break
                    continue
                }
                val text = String(p.data, p.offset, p.length, Charsets.UTF_8)
                val from = p.socketAddress
                val name = Unlock.nameIfGenuine(this, text) ?: continue
                val nonce = JSONObject(text).getString("n")
                main.post { asked(nonce, text, name, from) }
            }
        }.start()
    }

    // Main thread. The computer repeats its question every few seconds
    // until it has the answer or its sign-in screen goes away.
    private var current: String? = null
    private var heardAt = 0L
    private var answer: String? = null

    private fun asked(nonce: String, text: String, name: String, from: SocketAddress) {
        heardAt = System.currentTimeMillis()
        if (nonce == current) {
            answer?.let { send(it, from) } // it missed the answer
            return
        }
        current = nonce
        answer = null
        lastFrom = from
        val open = Intent(this, UnlockActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra("request", text)
        val tap = PendingIntent.getActivity(
            this, 2, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        notifications().notify(
            2,
            NotificationCompat.Builder(this, ASK)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("Lås upp $name?")
                .setContentText("Tryck och bekräfta med fingret")
                .setContentIntent(tap)
                .setFullScreenIntent(tap, true)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setAutoCancel(true)
                .build(),
        )
        if (MainActivity.visible) {
            try {
                startActivity(open)
            } catch (e: Exception) {
            }
        }
        main.removeCallbacks(watch)
        main.postDelayed(watch, 2000)
    }

    private var lastFrom: SocketAddress? = null

    /** Not asked any more (signed in some other way): take it away. */
    private val watch = object : Runnable {
        override fun run() {
            if (current == null) return
            if (System.currentTimeMillis() - heardAt > 8000) {
                current = null
                notifications().cancel(2)
                UnlockActivity.shown?.finish()
                return
            }
            main.postDelayed(this, 2000)
        }
    }

    /** From [UnlockActivity]: what to tell the computer. */
    fun answered(request: String, text: String?) {
        notifications().cancel(2)
        if (text == null || JSONObject(request).optString("n") != current) return
        answer = text
        lastFrom?.let { send(text, it) }
    }

    private fun send(text: String, to: SocketAddress) {
        val s = socket ?: return
        val b = text.toByteArray()
        Thread {
            for (i in 0 until 3) {
                try {
                    s.send(DatagramPacket(b, b.size, to))
                    Thread.sleep(120)
                } catch (e: Exception) {
                }
            }
        }.start()
    }

    private fun notifications() = getSystemService(NotificationManager::class.java)

    private fun openApp() = PendingIntent.getActivity(
        this, 1, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
    )

    private fun channels() {
        if (Build.VERSION.SDK_INT < 26) return
        notifications().createNotificationChannel(
            NotificationChannel(QUIET, "Lyssnar efter datorn", NotificationManager.IMPORTANCE_MIN),
        )
        notifications().createNotificationChannel(
            NotificationChannel(ASK, "Lås upp datorn", NotificationManager.IMPORTANCE_HIGH).apply {
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
        )
    }

    companion object {
        private const val PORT = 47823
        private const val QUIET = "unlock-quiet"
        private const val ASK = "unlock-ask"
        private var askedFullScreen = false
        var instance: UnlockService? = null
            private set

        /** Running exactly when this phone can unlock a computer. */
        fun update(c: Context) {
            val i = Intent(c, UnlockService::class.java)
            try {
                if (Unlock.computers(c) == 0) {
                    c.stopService(i)
                } else if (Build.VERSION.SDK_INT >= 26) {
                    c.startForegroundService(i)
                } else {
                    c.startService(i)
                }
            } catch (e: Exception) {
                // not from the background: when the app is opened
            }
        }

        /** Without it the question can't show outside the app. */
        fun askPermissions(a: Activity) {
            if (Build.VERSION.SDK_INT >= 33 &&
                a.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                a.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4783)
            }
            // Android 14 and later: showing over the lock screen is the
            // owner's choice, off by default. Without it the question is only
            // a line among the notifications.
            if (Build.VERSION.SDK_INT >= 34 && !askedFullScreen &&
                !a.getSystemService(NotificationManager::class.java).canUseFullScreenIntent()
            ) {
                askedFullScreen = true
                android.app.AlertDialog.Builder(a)
                    .setTitle("Visa frågan på låsskärmen?")
                    .setMessage(
                        "För att \"Lås upp datorn\" ska dyka upp direkt när telefonen är låst " +
                            "behöver OmniDrop få visa i helskärm. Slå på det på nästa sida.",
                    )
                    .setPositiveButton("Öppna inställningen") { _, _ ->
                        try {
                            a.startActivity(
                                Intent(
                                    android.provider.Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                                    android.net.Uri.parse("package:${a.packageName}"),
                                ),
                            )
                        } catch (e: Exception) {
                        }
                    }
                    .setNegativeButton("Inte nu", null)
                    .show()
            }
        }
    }
}

/** After a restart or an update of the app: listen again. */
class UnlockStarter : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent?) {
        if (i?.action == Intent.ACTION_BOOT_COMPLETED ||
            i?.action == Intent.ACTION_MY_PACKAGE_REPLACED
        ) UnlockService.update(c)
    }
}

/** Only the fingerprint question, on top of whatever the phone shows. */
class UnlockActivity : FragmentActivity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        shown = this
        ask(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        ask(intent)
    }

    private var asking: String? = null

    private fun ask(i: Intent?) {
        val request = i?.getStringExtra("request") ?: return finish()
        if (request == asking) return
        asking = request
        Unlock(this).answer(request) { text ->
            UnlockService.instance?.answered(request, text)
            if (asking == request) finish()
        }
    }

    override fun onDestroy() {
        if (shown === this) shown = null
        super.onDestroy()
    }

    companion object {
        var shown: UnlockActivity? = null
            private set
    }
}
