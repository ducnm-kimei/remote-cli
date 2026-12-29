package dev.remotecli.remote_cli

import android.Manifest
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream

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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "rc.clipboard")
            .setMethodCallHandler { call, result ->
                val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                when (call.method) {
                    "hasImage" -> {
                        val clip = clipboard.primaryClip
                        val has = clip != null && clip.itemCount > 0 && (
                            (clip.getItemAt(0).uri != null &&
                                contentResolver.getType(clip.getItemAt(0).uri)?.startsWith("image/") == true)
                        )
                        result.success(has)
                    }
                    "readImage" -> {
                        val clip = clipboard.primaryClip
                        val uri = if (clip != null && clip.itemCount > 0) clip.getItemAt(0).uri else null
                        if (uri == null) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        try {
                            val stream = contentResolver.openInputStream(uri)
                            val bitmap = stream?.use { BitmapFactory.decodeStream(it) }
                            if (bitmap == null) {
                                result.success(null)
                                return@setMethodCallHandler
                            }
                            val maxDim = 2048
                            val largest = maxOf(bitmap.width, bitmap.height)
                            val scaled = if (largest > maxDim) {
                                val ratio = maxDim.toFloat() / largest.toFloat()
                                Bitmap.createScaledBitmap(
                                    bitmap,
                                    (bitmap.width * ratio).toInt().coerceAtLeast(1),
                                    (bitmap.height * ratio).toInt().coerceAtLeast(1),
                                    true,
                                )
                            } else {
                                bitmap
                            }
                            val out = ByteArrayOutputStream()
                            scaled.compress(Bitmap.CompressFormat.JPEG, 85, out)
                            result.success(
                                mapOf(
                                    "bytes" to out.toByteArray(),
                                    "filename" to "clipboard.jpg",
                                    "mimeType" to "image/jpeg",
                                ),
                            )
                        } catch (_: Exception) {
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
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
