package app.thalionn.veilgrid

import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorManager
import android.hardware.TriggerEvent
import android.hardware.TriggerEventListener
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.maplibre.android.MapLibre
import org.maplibre.android.offline.OfflineManager
import java.io.File
import java.security.MessageDigest

class MainActivity : FlutterActivity() {
    // Must match AppLifecycleChannel.channelName on the Dart side.
    private val lifecycleChannel = "app.thalionn.veilgrid/lifecycle"

    // In-app updates distributed through GitHub Releases.
    private val updaterChannel = "app.thalionn.veilgrid/updater"

    // Lightweight foreground service used while the node is parked.
    private val keepAliveChannel = "app.thalionn.veilgrid/keepalive"

    // Hardware significant-motion wake (one-shot trigger sensor).
    private val motionChannel = "app.thalionn.veilgrid/motion"
    private var motionChannelRef: MethodChannel? = null
    private var motionListener: TriggerEventListener? = null

    private val sensorManager: SensorManager by lazy {
        getSystemService(Context.SENSOR_SERVICE) as SensorManager
    }

    private val significantMotionSensor: Sensor? by lazy {
        sensorManager.getDefaultSensor(Sensor.TYPE_SIGNIFICANT_MOTION)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Keep a large persistent basemap cache: re-panning and later sessions
        // then reuse tiles instead of downloading them again over cellular.
        try {
            MapLibre.getInstance(applicationContext)
            OfflineManager.getInstance(applicationContext)
                .setMaximumAmbientCacheSize(
                    512L * 1024 * 1024,
                    object : OfflineManager.FileSourceCallback {
                        override fun onSuccess() {}
                        override fun onError(message: String) {}
                    },
                )
        } catch (e: Exception) {
            android.util.Log.w("VeilGrid", "ambient cache setup failed", e)
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            lifecycleChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // Send the task to the background instead of finishing the
                // Activity. Finishing tears down the Flutter engine and stops
                // the location foreground service (GH #302); moveTaskToBack
                // keeps the service alive, matching Home-button behaviour.
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            keepAliveChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(KeepAliveService.start(this))
                "stop" -> {
                    KeepAliveService.stop(this)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        val motion = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            motionChannel,
        )
        motionChannelRef = motion
        motion.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(armSignificantMotion())
                "stop" -> {
                    disarmSignificantMotion()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            updaterChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstall" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else {
                        true
                    }
                    result.success(allowed)
                }

                // Opens the "install unknown apps" screen for Grid. Doing this
                // in-app is more reliable than relying on the installer's
                // "Settings" shortcut.
                "openInstallSettings" -> {
                    try {
                        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName"),
                            )
                        } else {
                            Intent(Settings.ACTION_SECURITY_SETTINGS)
                        }
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("settings_failed", e.message, null)
                    }
                }

                // Reject an APK that is not signed by the same certificate as
                // the installed app (or belongs to another package). Android
                // enforces this at install time too, but checking first gives
                // a clear error instead of a failed installer.
                "verifyApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    result.success(apkMatchesInstalledApp(File(path)))
                }

                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("bad_args", "Missing APK path", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = File(path)
                        if (!file.exists()) {
                            result.error("missing_apk", "APK not found", null)
                            return@setMethodCallHandler
                        }
                        val uri: Uri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            file,
                        )
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(
                                uri,
                                "application/vnd.android.package-archive",
                            )
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("install_failed", e.message, null)
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    /// Arms the one-shot significant-motion sensor. It fires once on real
    /// movement and is re-armed from the trigger callback.
    private fun armSignificantMotion(): Boolean {
        val sensor = significantMotionSensor ?: return false
        motionListener?.let { sensorManager.cancelTriggerSensor(it, sensor) }
        val listener = object : TriggerEventListener() {
            override fun onTrigger(event: TriggerEvent) {
                motionChannelRef?.invokeMethod("onSignificantMotion", null)
                sensorManager.requestTriggerSensor(this, sensor)
            }
        }
        motionListener = listener
        return sensorManager.requestTriggerSensor(listener, sensor)
    }

    private fun disarmSignificantMotion() {
        val sensor = significantMotionSensor
        val listener = motionListener
        if (sensor != null && listener != null) {
            sensorManager.cancelTriggerSensor(listener, sensor)
        }
        motionListener = null
    }

    private fun apkMatchesInstalledApp(file: File): Boolean {
        if (!file.exists()) return false
        val pm = packageManager
        val archive: PackageInfo? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pm.getPackageArchiveInfo(
                file.absolutePath,
                PackageManager.GET_SIGNING_CERTIFICATES,
            )
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageArchiveInfo(file.absolutePath, PackageManager.GET_SIGNATURES)
        }
        if (archive == null || archive.packageName != packageName) return false

        val installed: PackageInfo = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pm.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
            }
        } catch (e: Exception) {
            return false
        }

        val expected = certificates(installed)
        val actual = certificates(archive)
        return expected.isNotEmpty() && expected == actual
    }

    private fun certificates(info: PackageInfo): Set<String> {
        val result = mutableSetOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signing = info.signingInfo ?: return result
            val signers = if (signing.hasMultipleSigners()) {
                signing.apkContentsSigners
            } else {
                signing.signingCertificateHistory
            }
            signers?.forEach { result.add(sha256(it.toByteArray())) }
        } else {
            @Suppress("DEPRECATION")
            info.signatures?.forEach { result.add(sha256(it.toByteArray())) }
        }
        return result
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }
}
