package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class GattPolicyTest {
    @Test fun writeLimitUsesActualMtuAndNeverSplits() {
        assertEquals(20, GattPolicy.maxWriteLength(23))
        assertEquals(155, GattPolicy.maxWriteLength(158))
        assertTrue(GattPolicy.acceptsWrite(23, 20))
        assertFalse(GattPolicy.acceptsWrite(23, 21))
    }
}
