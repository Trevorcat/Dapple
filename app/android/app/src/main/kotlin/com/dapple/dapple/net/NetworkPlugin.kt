package com.dapple.dapple

import com.dapple.dapple.receiver.FtpBus
import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.net.wifi.WifiSsid
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import io.flutter.plugin.common.*
import java.security.SecureRandom
import org.json.JSONArray
import org.json.JSONObject

/**
 * Channel 'dapple/net': the phone's addresses, its own fixed hotspot and joining the camera's access point as a lease.
 * Knows nothing about Bluetooth; credentials for the stable hotspot come from [secrets].
 */
@SuppressLint("MissingPermission")
class NetworkPlugin(private val activity: Activity, messenger: BinaryMessenger, private val secrets: SecretStore) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val channel = MethodChannel(messenger, "dapple/net")
    private val events = EventChannel(messenger, "dapple/net_events")
    private val main = Handler(Looper.getMainLooper())
    private val wifi = activity.applicationContext.getSystemService(WifiManager::class.java)
    private var sink: EventChannel.EventSink? = null
    private var permissionContinuation: (() -> Unit)? = null
    private var permissionResult: MethodChannel.Result? = null
    private var cameraWifiPermissionResult: MethodChannel.Result? = null
    private var hotspot: WifiManager.LocalOnlyHotspotReservation? = null
    private var hotspotResult: MethodChannel.Result? = null
    private var hotspotGeneration = 0
    private var hotspotInfo: Map<String, String>? = null
    private var fixedHotspotRejectedThisSession = false
    private var disposed = false
    private val cameraWifi = CameraWifi(activity) { leaseId, reason ->
        sink?.success(mapOf("type" to "networkLost", "leaseId" to leaseId, "reason" to reason))
    }

    init { channel.setMethodCallHandler(this); events.setStreamHandler(this) }
    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) { sink = eventSink }
    override fun onCancel(arguments: Any?) { sink = null }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) { result.error("disposed", "Network transport is closed", null); return }
        try {
            when (call.method) {
                "addresses" -> result.success(LocalAddresses.list(FtpBus.hotspotInterfaces))
                "createHotspot" -> permissions(result) { createHotspot(result) }
                "joinCameraWifi" -> {
                    if (cameraWifiPermissionResult != null) { result.error("busy", "Camera Wi-Fi permission request is pending", null); return }
                    cameraWifiPermissionResult = result
                    permissions(result) {
                        cameraWifiPermissionResult = null
                        when {
                            FtpBus.running -> result.error("ftp_active", "Stop photo reception before joining the camera Wi-Fi", null)
                            hotspot != null || hotspotResult != null -> result.error("hotspot_active", "Release the phone hotspot before joining the camera Wi-Fi", null)
                            else -> cameraWifi.join(required(call, "ssid"), required(call, "password"), call.argument<String>("bssid"), result)
                        }
                    }
                    if (permissionResult !== result) cameraWifiPermissionResult = null
                }
                "releaseCameraWifi" -> {
                    val leaseId = call.argument<String>("leaseId")
                    if (leaseId == null && cameraWifiPermissionResult != null && permissionResult === cameraWifiPermissionResult) {
                        val cancelled = cameraWifiPermissionResult
                        cameraWifiPermissionResult = null; permissionResult = null; permissionContinuation = null
                        cancelled?.error("cancelled", "Camera Wi-Fi connection cancelled", null)
                    }
                    cameraWifi.release(leaseId); result.success(null)
                }
                "releaseHotspot" -> { releaseHotspot(); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (e: SecurityException) { methodFailure(result, "permission", "Platform denied permission for ${call.method}") }
        catch (e: Exception) { methodFailure(result, "net", "${call.method}: ${e.javaClass.simpleName}") }
    }

    private fun methodFailure(result: MethodChannel.Result, code: String, message: String) {
        if (cameraWifiPermissionResult === result) cameraWifiPermissionResult = null
        when {
            hotspotResult === result -> hotspotFailure(message)
            permissionResult === result -> { permissionResult = null; permissionContinuation = null; result.error(code, message, null) }
            else -> result.error(code, message, null)
        }
    }

    private fun required(call: MethodCall, key: String): String = requireNotNull(call.argument<String>(key)) { "$key is required" }
    private fun permissions(result: MethodChannel.Result, action: () -> Unit) {
        val needed = if (Build.VERSION.SDK_INT >= 33) listOf(Manifest.permission.NEARBY_WIFI_DEVICES) else listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        val missing = needed.filter { activity.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) { action(); return }
        if (permissionResult != null) { result.error("busy", "Permission request already pending", null); return }
        permissionResult = result
        permissionContinuation = action
        activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST)
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val result = permissionResult
        val action = permissionContinuation
        if (cameraWifiPermissionResult === result) cameraWifiPermissionResult = null
        permissionResult = null; permissionContinuation = null
        if (grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }) {
            try { action?.invoke() } catch (_: SecurityException) { if (result != null) methodFailure(result, "permission", "Platform denied nearby Wi-Fi permission") }
            catch (e: Exception) { if (result != null) methodFailure(result, "net", e.javaClass.simpleName) }
        } else result?.error("permission", "Nearby Wi-Fi permission denied", null)
        return true
    }

    private fun createHotspot(result: MethodChannel.Result) {
        if (cameraWifi.active) { result.error("camera_wifi_active", "Release the camera Wi-Fi connection before creating a phone hotspot", null); return }
        hotspotInfo?.let { result.success(it); return }
        if (hotspotResult != null || hotspot != null) { result.error("busy", "Hotspot is starting", null); return }
        if (Build.VERSION.SDK_INT < 36 || Build.VERSION.SDK_INT_FULL < Build.VERSION_CODES_FULL.BAKLAVA_1) {
            result.error("hotspot_unsupported", "此系统不能用固定名称和密码创建本地热点。请使用系统个人热点并保存一次名称和密码，或使用共同 Wi-Fi；不会创建新的随机热点。", null)
            return
        }
        if (fixedHotspotRejectedThisSession || fixedHotspotCapability.isRejected()) {
            result.error("hotspot_unsupported", "此手机系统已确认不采用固定热点配置，已停止自动重试。请开启系统个人热点并保存一次名称和密码，或使用共同 Wi-Fi。", null)
            return
        }
        val identity = try { stableHotspotIdentity() } catch (_: Exception) {
            result.error("hotspot_configuration", "无法读取或保存固定热点配置。请使用系统个人热点或共同 Wi-Fi；不会更换随机热点名称。", null)
            return
        }
        val configuration = SoftApConfiguration.Builder()
            .setWifiSsid(WifiSsid.fromBytes(identity.ssid.toByteArray(Charsets.UTF_8)))
            .setPassphrase(identity.password, SoftApConfiguration.SECURITY_TYPE_WPA2_PSK)
            .build()
        hotspotResult = result
        val generation = ++hotspotGeneration
        val before = LocalAddresses.list(FtpBus.hotspotInterfaces).map { "${it["iface"]}/${it["ip"]}" }.toSet()
        wifi.startLocalOnlyHotspotWithConfiguration(configuration, activity.mainExecutor, object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                if (disposed || generation != hotspotGeneration) { reservation.close(); return }
                hotspot = reservation
                val ssid: String?
                val password: String?
                if (Build.VERSION.SDK_INT >= 30) { ssid = reservation.softApConfiguration.ssid; password = reservation.softApConfiguration.passphrase }
                else { ssid = reservation.wifiConfiguration?.SSID?.removeSurrounding("\""); password = reservation.wifiConfiguration?.preSharedKey?.removeSurrounding("\"") }
                // Only equality flags and byte counts. Never log credentials,
                // SSID text/bytes, configuration objects, fingerprints or hashes.
                val actualConfiguration = reservation.softApConfiguration
                val expectedSsidBytes = identity.ssid.toByteArray(Charsets.UTF_8)
                val requestedSsidBytes = configuration.wifiSsid?.bytes
                val actualSsidBytes = actualConfiguration.wifiSsid?.bytes
                val deprecatedSsidBytes = ssid?.toByteArray(Charsets.UTF_8)
                Log.i("DappleNet", "stage=hotspotConfiguration " +
                    "expectedSsidEqualsDeprecated=${identity.ssid == ssid} " +
                    "expectedSsidEqualsWifiBytes=${actualSsidBytes?.contentEquals(expectedSsidBytes) == true} " +
                    "expectedSsidByteLength=${expectedSsidBytes.size} " +
                    "deprecatedSsidByteLength=${deprecatedSsidBytes?.size ?: -1} " +
                    "wifiSsidByteLength=${actualSsidBytes?.size ?: -1} " +
                    "wifiBytesEqualDeprecatedBytes=${actualSsidBytes != null && deprecatedSsidBytes != null && actualSsidBytes.contentEquals(deprecatedSsidBytes)} " +
                    "expectedPasswordEqualsActual=${identity.password == password} " +
                    "expectedPasswordByteLength=${identity.password.toByteArray(Charsets.UTF_8).size} " +
                    "actualPasswordByteLength=${password?.toByteArray(Charsets.UTF_8)?.size ?: -1} " +
                    "expectedSsidEqualsRequestedBytes=${requestedSsidBytes?.contentEquals(expectedSsidBytes) == true} " +
                    "requestedSsidEqualsReservationBytes=${requestedSsidBytes != null && actualSsidBytes != null && requestedSsidBytes.contentEquals(actualSsidBytes)} " +
                    "requestedPasswordEqualsReservation=${configuration.passphrase == actualConfiguration.passphrase} " +
                    "requestedSecurityEqualsReservation=${configuration.securityType == actualConfiguration.securityType} " +
                    "requestedConfigurationEqualsReservation=${configuration == actualConfiguration}")
                if (ssid.isNullOrEmpty() || password.isNullOrEmpty()) { hotspotFailure("Hotspot credentials unavailable"); return }
                if (!identity.matches(ssid, password)) {
                    fixedHotspotRejectedThisSession = true
                    try { fixedHotspotCapability.markRejected() } catch (_: Exception) {
                        Log.w("DappleNet", "stage=hotspotCapabilityPersistenceFailed")
                    }
                    hotspotFailure("系统未采用固定热点配置。请使用系统个人热点或共同 Wi-Fi；不会向相机添加新热点。")
                    return
                }
                val deadline = android.os.SystemClock.elapsedRealtime() + 15_000
                fun poll() {
                    if (generation != hotspotGeneration || hotspotResult == null) return
                    val ip = LocalAddresses.hotspotAddress(LocalAddresses.list(FtpBus.hotspotInterfaces), before)
                    if (ip != null) {
                        hotspotInfo = mapOf("ssid" to ssid, "password" to password, "ip" to ip)
                        val result = hotspotResult; hotspotResult = null; result?.success(hotspotInfo)
                    } else if (android.os.SystemClock.elapsedRealtime() >= deadline) hotspotFailure("Hotspot started but its local IPv4 address is unavailable")
                    else main.postDelayed({ poll() }, 250)
                }
                poll()
            }
            override fun onFailed(reason: Int) { if (generation == hotspotGeneration) hotspotFailure("Local hotspot failed ($reason)") }
            override fun onStopped() { if (generation == hotspotGeneration) { hotspotInfo = null; hotspot = null; hotspotFailure("Local hotspot stopped") } }
        })
        main.postDelayed({ if (generation == hotspotGeneration && hotspotResult != null) hotspotFailure("Hotspot start timed out") }, 30_000)
    }
    private val fixedHotspotCapability: HotspotCapabilityCache
        get() {
            val preferences = activity.getSharedPreferences(CAPABILITY_PREFS, Context.MODE_PRIVATE)
            return HotspotCapabilityCache(
                Build.FINGERPRINT,
                read = { preferences.getString("fixed_hotspot_rejected_build", null) },
                write = { build -> check(preferences.edit().putString("fixed_hotspot_rejected_build", build).commit()) },
            )
        }
    private fun stableHotspotIdentity(): HotspotCredentials = HotspotProfileStore(
        read = {
            secrets.read(HOTSPOT_PROFILE_KEY)?.let { raw ->
                val saved = JSONObject(raw)
                HotspotCredentials(saved.getString("ssid"), saved.getString("password"))
            }
        },
        previous = {
            // One-time migration: the first release stored the identity under a brand-named key. It is copied to
            // HOTSPOT_PROFILE_KEY by loadOrCreate (the old entry is left in place, so a downgrade still finds it).
            secrets.read(PREVIOUS_HOTSPOT_PROFILE_KEY)?.let { raw ->
                val saved = JSONObject(raw)
                HotspotCredentials(saved.getString("ssid"), saved.getString("password"))
            }
        },
        write = { credentials ->
            secrets.write(HOTSPOT_PROFILE_KEY, JSONObject().put("ssid", credentials.ssid).put("password", credentials.password).toString())
        },
        legacy = {
            secrets.read(LEGACY_PROFILE_KEY)?.let { raw ->
                val profile = JSONObject(raw)
                // Current ssid/password are saved BEFORE CC71 succeeds and may
                // describe an AP the camera rejected. Only apProfile is written
                // after a successful AP transaction; migrate that confirmed pair.
                val confirmed = profile.optString("apProfile", "")
                if (!profile.optBoolean("usePhoneHotspot", false) || confirmed.isEmpty() || confirmed == "null") null
                else {
                    val pair = JSONArray(confirmed)
                    require(pair.length() == 2)
                    HotspotCredentials(pair.getString(0), pair.getString(1))
                }
            }
        },
        generate = {
            val random = SecureRandom()
            val suffix = ByteArray(6).also(random::nextBytes).joinToString("") { "%02x".format(it.toInt() and 255) }
            val password = Base64.encodeToString(ByteArray(18).also(random::nextBytes), Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
            HotspotCredentials("Dapple-$suffix", password)
        },
    ).loadOrCreate()
    private fun hotspotFailure(message: String) { val result = hotspotResult; hotspotResult = null; releaseHotspot(); result?.error("hotspot", message, null) }
    private fun releaseHotspot() {
        hotspotGeneration++
        val result = hotspotResult; hotspotResult = null
        result?.error("cancelled", "Hotspot released", null)
        hotspotInfo = null; val old = hotspot; hotspot = null; try { old?.close() } catch (_: Exception) {}
    }

    fun dispose() {
        cameraWifi.dispose()
        disposed = true; releaseHotspot()
        permissionResult?.error("cancelled", "Network transport disposed", null); permissionResult = null; permissionContinuation = null
        cameraWifiPermissionResult = null
        main.removeCallbacksAndMessages(null); sink = null
        channel.setMethodCallHandler(null); events.setStreamHandler(null)
    }
    companion object {
        private const val PERMISSION_REQUEST = 7514
        private const val HOTSPOT_PROFILE_KEY = "camera.hotspot.stable.v1"
        // Storage names written by the first release (it only knew one brand). Kept byte for byte so the hotspot choice,
        // the capability cache and the pre-driver profile of a phone that already paired keep working.
        private const val PREVIOUS_HOTSPOT_PROFILE_KEY = "sony.hotspot.stable.v1"
        private const val CAPABILITY_PREFS = "sony_platform_capabilities"
        private const val LEGACY_PROFILE_KEY = "sony.alpha7rv.profile.v1"
    }
}
