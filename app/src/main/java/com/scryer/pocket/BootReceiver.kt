package com.scryer.pocket

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Starts ScryerService after boot when the user enabled auto-start. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED &&
            ScryerService.prefs(context).getBoolean("start_on_boot", false)
        ) {
            ScryerService.start(context)
        }
    }
}

