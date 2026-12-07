package com.dapple.dapple

import java.net.Inet4Address
import java.net.NetworkInterface

/** The one enumeration of this phone's IPv4 addresses, used by the network channel and the FTP service alike. */
internal object LocalAddresses {
    /** Non-loopback IPv4 addresses with their interface names (wlan0, ap0, swlan0, ...). [hotspotInterfaces] marks the phone's own hotspot when known. */
    fun list(hotspotInterfaces: Set<String>? = null): List<Map<String, Any>> {
        val out = ArrayList<Map<String, Any>>()
        try {
            for (ni in NetworkInterface.getNetworkInterfaces()) {
                if (!ni.isUp || ni.isLoopback) continue
                for (a in ni.inetAddresses) {
                    if (a is Inet4Address && !a.isLoopbackAddress) {
                        out.add(mutableMapOf<String, Any>("iface" to ni.name, "ip" to (a.hostAddress ?: "")).apply {
                            if (hotspotInterfaces != null) put("hotspot", ni.name in hotspotInterfaces)
                        })
                    }
                }
            }
        } catch (_: Exception) {}
        return out.sortedWith(compareBy({ it["iface"].toString() }, { it["ip"].toString() }))
    }

    /** The phone's address on a hotspot interface that did not exist in [before] ("iface/ip" pairs). */
    fun hotspotAddress(addresses: List<Map<String, Any>>, before: Set<String>): String? = addresses
        .firstOrNull {
            val iface = it["iface"].toString()
            val ip = it["ip"].toString()
            val wifiInterface = iface.startsWith("wlan") || iface.startsWith("ap") || iface.startsWith("swlan") || iface.startsWith("softap") || iface.startsWith("bridge")
            (it["hotspot"] == true || (wifiInterface && "$iface/$ip" !in before)) &&
                !ip.startsWith("169.254.") && !ip.startsWith("127.") && ip != "0.0.0.0"
        }?.get("ip")?.toString()
}
