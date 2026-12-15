package com.scryer.pocket

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.io.File

/** Live tail of filesDir/scryer.log (last 64 KiB, refreshed twice a second). */
class LogViewerActivity : AppCompatActivity() {

    private lateinit var textView: TextView
    private lateinit var scrollView: ScrollView
    private val handler = Handler(Looper.getMainLooper())
    private val refresh = object : Runnable {
        override fun run() {
            render()
            handler.postDelayed(this, 500)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        scrollView = ScrollView(this)
        textView = TextView(this).apply {
            setTextIsSelectable(true)
            textSize = 12f
        }
        scrollView.addView(
            textView,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )
        setContentView(scrollView)
        title = "scryer.log"
        render()
    }

    private fun render() {
        val log = File(filesDir, "scryer.log")
        val text = if (!log.exists()) "(no log yet - is the service running?)"
        else log.readBytes().let { b ->
            val from = maxOf(0, b.size - 64 * 1024)
            String(b, from, b.size - from, Charsets.UTF_8)
        }
        textView.text = text
        scrollView.post { scrollView.fullScroll(ScrollView.FOCUS_DOWN) }
    }

    override fun onResume() { super.onResume(); handler.post(refresh) }
    override fun onPause() { super.onPause(); handler.removeCallbacks(refresh) }
}

