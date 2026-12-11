package dev.bookq.poccmp

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val serverUrl = intent.getStringExtra("serverURL") ?: DEFAULT_SERVER_URL
        val startReader = intent.getBooleanExtra("pocStartReader", false)
        setContent {
            App(serverUrl = serverUrl, startReader = startReader)
        }
    }
}
