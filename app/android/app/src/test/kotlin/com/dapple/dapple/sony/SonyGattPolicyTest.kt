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
}
