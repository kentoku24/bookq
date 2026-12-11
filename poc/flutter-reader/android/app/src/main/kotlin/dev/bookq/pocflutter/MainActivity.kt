package dev.bookq.pocflutter

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bookq/config")
            .setMethodCallHandler { call, result ->
                if (call.method == "config") {
                    result.success(
                        mapOf(
                            "serverURL" to intent.getStringExtra("serverURL"),
                            "pocStartReader" to intent.getBooleanExtra("pocStartReader", false),
                        ),
                    )
                } else {
                    result.notImplemented()
                }
            }
    }
}
