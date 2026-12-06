package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class SonyGattPolicyTest {
    @Test fun writeLimitUsesActualMtuAndNeverSplits() {
        assertEquals(20, SonyGattPolicy.maxWriteLength(23))
        assertEquals(155, SonyGattPolicy.maxWriteLength(158))
        assertTrue(SonyGattPolicy.acceptsWrite(23, 20))
        assertFalse(SonyGattPolicy.acceptsWrite(23, 21))
    }
    @Test fun hotspotSelectionDoesNotChooseExistingWifiOrCellularAddress() {
        val before = setOf("wlan0/192.168.1.5", "rmnet0/10.0.0.2")
        assertNull(SonyGattPolicy.hotspotAddress(listOf(mapOf("iface" to "wlan0", "ip" to "192.168.1.5")), before))
        assertEquals("192.168.42.1", SonyGattPolicy.hotspotAddress(listOf(mapOf("iface" to "wlan2", "ip" to "192.168.42.1")), before))
    }
}
