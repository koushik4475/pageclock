package com.example.pageclock

import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private val installerChannel = "com.example.pageclock/apk_installer"
    private val callsChannel = "com.example.pageclock/calls"

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, callsChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "canUseFullScreenIntent" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                            result.success(nm.canUseFullScreenIntent())
                        } else {
                            result.success(true)
                        }
                    }
                    "requestFullScreenIntent" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                            try {
                                val intent = Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT).apply {
                                    data = Uri.parse("package:$packageName")
                                }
                                startActivity(intent)
                                result.success(true)
                            } catch (e: Exception) {
                                result.success(false)
                            }
                        } else {
                            result.success(true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, installerChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("INVALID_APK_PATH", "APK path is missing.", null)
                    return@setMethodCallHandler
                }

                val apk = try {
                    File(path).canonicalFile
                } catch (error: Exception) {
                    result.error(
                        "INVALID_APK_PATH",
                        "The APK path could not be resolved.",
                        error.message
                    )
                    return@setMethodCallHandler
                }
                val cacheRoot = try {
                    cacheDir.canonicalFile.path + File.separator
                } catch (error: Exception) {
                    result.error(
                        "APK_CACHE_UNAVAILABLE",
                        "PageClock's temporary cache is unavailable.",
                        error.message
                    )
                    return@setMethodCallHandler
                }
                val validCachedApk =
                    apk.isFile &&
                    apk.canRead() &&
                    apk.path.startsWith(cacheRoot) &&
                    apk.name.endsWith(".apk", ignoreCase = true)
                if (!validCachedApk) {
                    result.error(
                        "INVALID_APK_FILE",
                        "The installer only accepts readable APK files inside PageClock's temporary cache.",
                        null
                    )
                    return@setMethodCallHandler
                }

                // Do not read any payload bytes until the canonical path has
                // been proven to be a regular APK inside the private cache.
                val validSize = apk.length() in 1L..(200L * 1024L * 1024L)
                val hasZipHeader = runCatching {
                    apk.inputStream().use { input ->
                        val header = ByteArray(4)
                        input.read(header) == 4 &&
                            header[0] == 0x50.toByte() &&
                            header[1] == 0x4B.toByte() &&
                            header[2] == 0x03.toByte() &&
                            header[3] == 0x04.toByte()
                    }
                }.getOrDefault(false)
                if (!validSize || !hasZipHeader) {
                    result.error(
                        "INVALID_APK_FILE",
                        "The cached APK must be ZIP-formatted, non-empty and no larger than 200 MB.",
                        null
                    )
                    return@setMethodCallHandler
                }

                try {
                    val apkUri: Uri = FileProvider.getUriForFile(
                        this,
                        "${applicationContext.packageName}.fileprovider",
                        apk
                    )
                    val installIntent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(apkUri, "application/vnd.android.package-archive")
                        clipData = ClipData.newRawUri("PageClock APK update", apkUri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    // Launch directly instead of preflighting resolveActivity().
                    // Android 11+ package-visibility filtering can make resolver
                    // queries return null even when startActivity can resolve it.
                    startActivity(installIntent)
                    result.success(true)
                } catch (error: ActivityNotFoundException) {
                    result.error("NO_PACKAGE_INSTALLER", "Android Package Installer is unavailable.", error.message)
                } catch (error: Exception) {
                    result.error("INSTALLER_LAUNCH_FAILED", error.message ?: "Could not launch Android Package Installer.", null)
                }
            }
    }
}
