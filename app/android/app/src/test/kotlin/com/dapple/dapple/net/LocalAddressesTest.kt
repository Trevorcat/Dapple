package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class LocalAddressesTest {
    @Test fun hotspotSelectionDoesNotChooseExistingWifiOrCellularAddress() {
        val before = setOf("wlan0/192.168.1.5", "rmnet0/10.0.0.2")
        assertNull(LocalAddresses.hotspotAddress(listOf(mapOf("iface" to "wlan0", "ip" to "192.168.1.5")), before))
        assertEquals("192.168.42.1", LocalAddresses.hotspotAddress(listOf(mapOf("iface" to "wlan2", "ip" to "192.168.42.1")), before))
    }
}
