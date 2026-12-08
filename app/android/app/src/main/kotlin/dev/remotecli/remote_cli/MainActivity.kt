package dev.remotecli.remote_cli

import android.Manifest
import android.app.NotificationManager
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var notificationDenied = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "rc.notifications")
            .setMethodCallHandler { call, result ->
                if (call.method != "getPermissionState") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
                val state = when {
                    manager.areNotificationsEnabled() -> "granted"
                    Build.VERSION.SDK_INT < 33 -> "denied"
                    checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                        PackageManager.PERMISSION_GRANTED -> "denied"
                    shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS) -> "denied"
                    notificationDenied -> "denied"
                    // Android does not expose not-asked vs permanently denied here.
                    // A request is safe: the OS will not show a blocked prompt again.
                    else -> "unknown"
                }
                result.success(state)
            }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        val index = permissions.indexOf(Manifest.permission.POST_NOTIFICATIONS)
        if (index >= 0 && index < grantResults.size) {
            // Only remember an actual OS answer, for this Activity's lifetime.
            notificationDenied = grantResults[index] != PackageManager.PERMISSION_GRANTED
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
