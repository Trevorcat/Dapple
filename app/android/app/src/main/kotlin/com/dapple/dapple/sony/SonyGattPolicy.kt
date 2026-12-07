package com.dapple.dapple

/** GATT write limits kept platform independent for deterministic tests. */
internal object SonyGattPolicy {
    fun maxWriteLength(mtu: Int) = (mtu - 3).coerceIn(20, 512)
    fun acceptsWrite(mtu: Int, size: Int) = size >= 0 && size <= maxWriteLength(mtu)
}
