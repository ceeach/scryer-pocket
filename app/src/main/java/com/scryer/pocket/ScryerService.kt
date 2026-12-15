package com.scryer.pocket

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Environment
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Foreground service that supervises the native Rust `libscryer.so` binary.
 *
 * The binary lives in `applicationInfo.nativeLibraryDir` (extracted from
 * jniLibs by the package manager with the exec bit set, which satisfies the
 * Android 10+ W^X policy: the app never writes an executable, it only executes
 * a read-only file it shipped).
 */
class ScryerService : Service() {

    companion object {
        const val ACTION_START = "com.scryer.pocket.action.START"
        const val ACTION_STOP = "com.scryer.pocket.action.STOP"
        const val ACTION_RESTART = "com.scryer.pocket.action.RESTART"
        const val NOTIFICATION_ID = 42
        private const val TAG = "ScryerService"
        private const val LOG_MAX_BYTES = 2L * 1024 * 1024   // rotate scryer.log above 2 MiB

        /** Observable process status for the dashboard UI. */
        data class Status(val running: Boolean, val port: Int, val restartCount: Int)
        private val _status = MutableStateFlow(Status(false, 8080, 0))
        val status: StateFlow<Status> = _status

        fun prefs(context: Context): SharedPreferences =
            context.getSharedPreferences("scryer", Context.MODE_PRIVATE)

        fun start(context: Context) {
            context.startForegroundService(
                Intent(context, ScryerService::class.java).setAction(ACTION_START)
            )
        }

        fun stop(context: Context) {
            context.startService(
                Intent(context, ScryerService::class.java).setAction(ACTION_STOP)
            )
        }

        fun restart(context: Context) {
            context.startService(
                Intent(context, ScryerService::class.java).setAction(ACTION_RESTART)
            )
        }
    }

    private val shouldRun = AtomicBoolean(false)
    private var process: Process? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var supervisor: Thread? = null
    private var port = 8080
    private var restartCount = 0

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                shouldRun.set(false)
                killChild()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                _status.value = _status.value.copy(running = false)
                return START_NOT_STICKY
            }
            ACTION_RESTART -> {
                shouldRun.set(true)
                killChild() // supervisor thread relaunches it
            }
            else -> shouldRun.set(true)
        }

        port = prefs(this).getInt("port", 8080)

        startAsForeground()

        if (wakeLock == null) {
            wakeLock = (getSystemService(POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ScryerPocket:scryer")
                .apply { setReferenceCounted(false); acquire() }
        }

        if (supervisor?.isAlive != true) {
            supervisor = Thread({ supervise() }, "scryer-supervisor").apply { start() }
        }
        return START_STICKY
    }

    private fun startAsForeground() {
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(
                getString(R.string.notif_channel).hashCode().toString(),
                getString(R.string.notif_channel),
                NotificationManager.IMPORTANCE_LOW
            )
        )
        val pi = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notif: Notification = Notification.Builder(this, getString(R.string.notif_channel).hashCode().toString())
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(getString(R.string.notif_title))
            .setContentText(getString(R.string.notif_text, port))
            .setContentIntent(pi)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notif)
        }
    }

    /** Builds the environment Scryer expects, mapping everything into filesDir. */
    private fun buildEnv(dataDir: File, logFile: File): Map<String, String> {
        val env = mutableMapOf<String, String>()
        // Inherit PATH etc. from the app process, then override.
        env.putAll(System.getenv())

        // Scryer's own contract (see crates/scryer/src/environment_file.rs):
        env["SCRYER_BIND"] = "0.0.0.0:$port"
        env["SCRYER_DATA_DIR"] = dataDir.absolutePath
        env["SCRYER_DB_PATH"] = File(dataDir, "scryer.db").absolutePath
        env["SCRYER_DISABLE_PLATFORM_KEYSTORE"] = "true" // no Secret Service / keyring on Android
        env["SCRYER_ALLOW_EPHEMERAL_ENCRYPTION_KEY"] = "false"
        env["SCRYER_ENCRYPTION_KEY"] = loadOrCreateEncryptionKey(dataDir)
        env["SCRYER_LOG_FILE"] = logFile.absolutePath
        env["SCRYER_OPEN_BROWSER"] = "false"

        // The native binary also needs a sane HOME/TMPDIR for its own temp files.
        env["HOME"] = dataDir.absolutePath
        env["TMPDIR"] = cacheDir.absolutePath
        env["XDG_CONFIG_HOME"] = File(filesDir, "scryer/config").absolutePath
        env["XDG_DATA_HOME"] = dataDir.absolutePath

        // Android storage layout for media libraries configured from the web UI.
        env["EXTERNAL_STORAGE"] = Environment.getExternalStorageDirectory().absolutePath

        // jemalloc background thread (harmless when Scryer uses Bionic malloc).
        env["MALLOC_CONF"] = "background_thread:true,metadata_thp:auto"
        return env
    }

    /** Stable base64 32-byte key, stored 0600 inside filesDir. */
    private fun loadOrCreateEncryptionKey(dataDir: File): String {
        val keyFile = File(dataDir, "encryption.key")
        if (keyFile.exists()) return keyFile.readText().trim()
        val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val key = Base64.getEncoder().encodeToString(bytes)
        keyFile.parentFile?.mkdirs()
        keyFile.writeText(key)
        keyFile.setReadable(true, true)
        keyFile.setWritable(true, true)
        return key
    }

    /**
     * Supervision loop: launch the binary, tee stdout/stderr into a rolling
     * scryer.log, and relaunch with exponential backoff after unexpected exits.
     */
    private fun supervise() {
        var backoffMs = 1_000L
        val maxBackoff = 30_000L

        while (shouldRun.get() && !Thread.currentThread().isInterrupted) {
            val dataDir = File(filesDir, "scryer").apply { mkdirs() }
            val logFile = File(filesDir, "scryer.log")
            val bin = File(applicationInfo.nativeLibraryDir, "libscryer.so")

            if (!bin.canExecute()) {
                appendLog(logFile, "FATAL: ${bin.absolutePath} missing or not executable")
                _status.value = _status.value.copy(running = false)
                break
            }

            val pb = ProcessBuilder(bin.absolutePath)
                .redirectErrorStream(true)
            pb.environment().apply { putAll(buildEnv(dataDir, logFile)) }

            try {
                val p = pb.start()
                process = p
                _status.value = Status(running = true, port = port, restartCount = restartCount)
                backoffMs = 1_000L
                Log.i(TAG, "scryer started (pid ${p.pid()}, port $port)")

                // Pump child output into the rolling log until it exits.
                BufferedReader(InputStreamReader(p.inputStream)).use { reader ->
                    val line = StringBuilder()
                    while (shouldRun.get()) {
                        val c = reader.read()
                        if (c == -1) break
                        if (c == '\n') {
                            appendLog(logFile, line.toString())
                            line.setLength(0)
                        } else line.append(c.toChar())
                        if (line.length > 8192) { // runaway line guard
                            appendLog(logFile, line.toString()); line.setLength(0)
                        }
                    }
                }
                p.waitFor()
                val code = p.exitValue()
                appendLog(logFile, "scryer exited with code $code")

                if (shouldRun.get()) {
                    restartCount++
                    _status.value = _status.value.copy(running = false, restartCount = restartCount)
                    Log.w(TAG, "scryer crashed (code $code); restarting in ${backoffMs}ms")
                    Thread.sleep(backoffMs)
                    backoffMs = (backoffMs * 2).coerceAtMost(maxBackoff)
                }
            } catch (e: Exception) {
                appendLog(logFile, "supervisor error: ${e.message}")
                if (shouldRun.get()) {
                    Thread.sleep(backoffMs)
                    backoffMs = (backoffMs * 2).coerceAtMost(maxBackoff)
                }
            } finally {
                process = null
            }
        }
        _status.value = _status.value.copy(running = false)
    }

    /** Appends one line, rotating `scryer.log` -> `scryer.log.1` at LOG_MAX_BYTES. */
 private fun appendLog(logFile: File, line: String) {
        try {
            if (logFile.exists() && logFile.length() > LOG_MAX_BYTES) {
                val old = File(logFile.parentFile, "scryer.log.1")
                old.delete()
                logFile.renameTo(old)
            }
            FileOutputStream(logFile, true).use { it.write((line + "\n").toByteArray()) }
        } catch (e: Exception) {
            Log.w(TAG, "log append failed: ${e.message}")
        }
    }

    private fun killChild() {
        process?.let { p ->
            runCatching {
                // SIGTERM for a graceful shutdown; escalate if needed.
                ProcessBuilder("sh", "-c", "kill -TERM ${p.pid()} 2>/dev/null; sleep 3; kill -KILL ${p.pid()} 2>/dev/null")
                    .start().waitFor()
                p.destroyForcibly()
            }
        }
        process = null
    }

    override fun onDestroy() {
        shouldRun.set(false)
        killChild()
        supervisor?.interrupt()
        wakeLock?.takeIf { it.isHeld }?.release()
        wakeLock = null
        _status.value = _status.value.copy(running = false)
        super.onDestroy()
    }
}

