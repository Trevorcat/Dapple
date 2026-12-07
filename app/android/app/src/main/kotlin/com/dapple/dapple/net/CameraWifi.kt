package com.dapple.dapple

import android.annotation.SuppressLint
import android.app.Activity
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.MacAddress
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address
import java.util.UUID

/** Public Android peer Wi-Fi API; credentials stay in memory and are never logged. */
@SuppressLint("MissingPermission")
internal class CameraWifi(activity: Activity, onLost: (String, String) -> Unit) {
    private val manager = activity.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val session = CameraWifiSession(object : CameraWifiBackend<Network> {
        override fun currentBinding(): Network? = manager.boundNetworkForProcess
        override fun bind(network: Network?) = manager.bindProcessToNetwork(network)
        override fun request(target: CameraWifiTarget, callbacks: CameraWifiCallbacks<Network>): () -> Unit {
            val specifier = WifiNetworkSpecifier.Builder().setSsid(target.ssid).setWpa2Passphrase(target.password)
            target.bssid?.let { specifier.setBssid(MacAddress.fromString(it)) }
            val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specifier.build()).build()
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { callbacks.available(network) }
                override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                    val ip = properties.linkAddresses.map { it.address }.filterIsInstance<Inet4Address>()
                        .firstOrNull { !it.isLoopbackAddress && !it.isLinkLocalAddress && !it.isAnyLocalAddress }?.hostAddress ?: return
                    val iface = properties.interfaceName ?: return
                    val gateway = properties.routes.mapNotNull { it.gateway }.filterIsInstance<Inet4Address>()
                        .firstOrNull { !it.isAnyLocalAddress && !it.isLoopbackAddress }?.hostAddress
                    callbacks.properties(network, CameraWifiInfo(ip, iface, gateway))
                }
                override fun onLost(network: Network) { callbacks.lost(network) }
                override fun onUnavailable() { callbacks.unavailable() }
            }
            manager.requestNetwork(request, callback, main, 45_000)
            return { manager.unregisterNetworkCallback(callback) }
        }
    }, onLost)
    val active get() = session.active

    fun join(ssid: String, password: String, bssid: String?, result: MethodChannel.Result) {
        val target = try {
            require(ssid.toByteArray(Charsets.UTF_8).size in 1..32 && !ssid.contains('\u0000'))
            require(password.length in 8..63 && password.all { it.code in 0x20..0x7e })
            val normalizedBssid = bssid?.takeIf { it.isNotBlank() }?.let { MacAddress.fromString(it).toString() }
            CameraWifiTarget(ssid, password, normalizedBssid)
        } catch (_: Exception) { result.error("wifi_parameters", "Camera Wi-Fi credentials are invalid", null); return }
        val id = UUID.randomUUID().toString()
        val deadline = Runnable { session.timeout(id) }
        main.postDelayed(deadline, 45_000)
        session.join(id, target) { outcome ->
            main.removeCallbacks(deadline)
            val info = outcome.info
            if (info != null) result.success(mutableMapOf<String, Any>("leaseId" to outcome.leaseId!!, "ip" to info.ip, "iface" to info.iface).apply {
                info.cameraHost?.let { put("cameraHost", it) }
            }) else result.error(outcome.error ?: "wifi", when (outcome.error) {
                "permission" -> "Camera Wi-Fi permission denied"
                "cancelled" -> "Camera Wi-Fi connection cancelled"
                "busy" -> "Another camera Wi-Fi connection is active"
                "timeout", "unavailable" -> "Camera Wi-Fi was not approved or could not connect before the deadline"
                "routing" -> "Could not route camera traffic over the selected Wi-Fi network"
                else -> "Camera Wi-Fi connection failed"
            }, null)
        }
    }
    fun release(leaseId: String? = null) { session.release(leaseId) }
    fun dispose() { session.release(); main.removeCallbacksAndMessages(null) }
}
