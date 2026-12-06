package com.dapple.dapple

/** Limits and address selection kept platform independent for deterministic tests. */
internal object SonyGattPolicy {
    fun maxWriteLength(mtu: Int) = (mtu - 3).coerceIn(20, 512)
    fun acceptsWrite(mtu: Int, size: Int) = size >= 0 && size <= maxWriteLength(mtu)
    fun hotspotAddress(addresses: List<Map<String, Any>>, before: Set<String>): String? = addresses
        .firstOrNull {
            val iface = it["iface"].toString()
            val ip = it["ip"].toString()
            val wifiInterface = iface.startsWith("wlan") || iface.startsWith("ap") || iface.startsWith("swlan") || iface.startsWith("softap") || iface.startsWith("bridge")
            (it["hotspot"] == true || (wifiInterface && "$iface/$ip" !in before)) &&
                !ip.startsWith("169.254.") && !ip.startsWith("127.") && ip != "0.0.0.0"
        }?.get("ip")?.toString()
}
