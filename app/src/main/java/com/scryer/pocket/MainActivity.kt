package com.scryer.pocket

import android.Manifest
import android.Manifest.permission.POST_NOTIFICATIONS
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.PowerManager
import android.provider.Settings
import android.widget.Button
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.android.material.materialswitch.MaterialSwitch
import kotlinx.coroutines.launch
import java.net.NetworkInterface

class MainActivity : AppCompatActivity() {

    private lateinit var statusText: TextView
    private lateinit var urlText: TextView
    private lateinit var bootSwitch: MaterialSwitch

    private val notifPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (!granted) toast(getString(R.string.permission_notifications_rationale))
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        statusText = findViewById(R.id.statusText)
        urlText = findViewById(R.id.urlText)
        bootSwitch = findViewById(R.id.bootSwitch)

        findViewById<Button>(R.id.startButton).setOnClickListener {
            ensurePermissionsThen { ScryerService.start(this) }
        }
        findViewById<Button>(R.id.stopButton).setOnClickListener { ScryerService.stop(this) }
        findViewById<Button>(R.id.restartButton).setOnClickListener {
            ensurePermissionsThen { ScryerService.restart(this) }
        }
        findViewById<Button>(R.id.openWebButton).setOnClickListener {
            startActivity(Intent(this, WebUiActivity::class.java))
        }
        findViewById<Button>(R.id.viewLogButton).setOnClickListener {
            startActivity(Intent(this, LogViewerActivity::class.java))
        }

        bootSwitch.isChecked = ScryerService.prefs(this).getBoolean("start_on_boot", false)
        bootSwitch.setOnCheckedChangeListener { _, checked ->
            ScryerService.prefs(this).edit().putBoolean("start_on_boot", checked).apply()
        }

        findViewById<Button>(R.id.permNotificationsButton).setOnClickListener { requestNotificationPermission() }
        findViewById<Button>(R.id.permFilesButton).setOnClickListener { requestAllFilesAccess() }
        findViewById<Button>(R.id.permBatteryButton).setOnClickListener { requestBatteryExemption() }

        observeStatus()
        // First run: walk the user through the three permission grants.
        ensurePermissionsThen { }
    }

    private fun observeStatus() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                ScryerService.status.collect { s ->
                    statusText.text = if (s.running)
                        getString(R.string.status_running)
                    else getString(R.string.status_stopped)
                    val ip = deviceIpv4(this@MainActivity) ?: "127.0.0.1"
                    urlText.text = "http://$ip:${s.port}   •   http://127.0.0.1:${s.port}" +
                        if (s.restartCount > 0) "   •   restarts: ${s.restartCount}" else ""
                }
            }
        }
    }

    /** Guided runtime permission flow: notifications, All Files Access, battery. */
    private fun ensurePermissionsThen(onReady: () -> Unit) {
        // 1. Notifications (Android 13+)
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notifPermission.launch(POST_NOTIFICATIONS)
        }
        // 2. All Files Access - required so the native binary can read, move
        //    and hardlink media anywhere under /storage/emulated/0.
        if (!Environment.isExternalStorageManager()) {
            toast(getString(R.string.permission_files_rationale))
            requestAllFilesAccess()
        }
        // 3. Battery optimization exemption.
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        if (!pm.isIgnoringBatteryOptimizations(packageName)) {
            requestBatteryExemption()
        }
        onReady()
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33) notifPermission.launch(POST_NOTIFICATIONS)
    }

    private fun requestAllFilesAccess() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName")
                )
            )
        } catch (_: Exception) {
            startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
        }
    }

    private fun requestBatteryExemption() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")
                )
            )
        } catch (_: Exception) {
            toast(getString(R.string.permission_battery_rationale))
        }
    }

    private fun toast(msg: String) = Toast.makeText(this, msg, Toast.LENGTH_LONG).show()

    companion object {
        /** Best-effort LAN IPv4 of the device for the dashboard URL. */
        fun deviceIpv4(context: Context): String? {
            runCatching {
                @Suppress("DEPRECATION")
                val wm = context.applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
                val ip = wm?.connectionInfo?.ipAddress ?: 0
                if (ip != 0) {
                    return String.format(
                        "%d.%d.%d.%d", ip and 0xff, ip shr 8 and 0xff, ip shr 16 and 0xff, ip shr 24 and 0xff
                    )
                }
            }
            // Fallback: any non-loopback, up IPv4 address.
            return runCatching {
                java.util.Collections.list(NetworkInterface.getNetworkInterfaces()).asSequence()
                    .filter { it.isUp && !it.isLoopback }
                    .flatMap { java.util.Collections.list(it.inetAddresses).asSequence() }
                    .firstOrNull { it is java.net.Inet4Address }
                    ?.hostAddress
            }.getOrNull()
        }
    }
}

