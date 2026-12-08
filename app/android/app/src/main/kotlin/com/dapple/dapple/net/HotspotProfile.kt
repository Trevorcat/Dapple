package com.dapple.dapple

/** An install's fixed AP identity; never include its values in diagnostics. */
internal class HotspotCredentials(val ssid: String, val password: String) {
    fun validated(): HotspotCredentials {
        require(ssid.toByteArray(Charsets.UTF_8).size in 1..32 && !ssid.contains('\u0000')) { "Invalid fixed hotspot SSID" }
        require(password.length in 8..63 && password.all { it.code in 0x20..0x7e }) { "Invalid fixed hotspot password" }
        return this
    }
    fun matches(actualSsid: String?, actualPassword: String?) = ssid == actualSsid && password == actualPassword
    override fun toString() = "HotspotCredentials(redacted)"
}

/** Persist before starting an AP. Corrupt/unreadable storage must never rotate it. */
internal class HotspotProfileStore(
    private val read: () -> HotspotCredentials?,
    private val write: (HotspotCredentials) -> Unit,
    private val legacy: () -> HotspotCredentials?,
    /** The identity under the storage key of the first release; copied to the current key once. */
    private val previous: () -> HotspotCredentials? = { null },
    private val generate: () -> HotspotCredentials,
) {
    fun loadOrCreate(): HotspotCredentials {
        read()?.let { return it.validated() }
        val chosen = (previous() ?: legacy() ?: generate()).validated()
        write(chosen)
        return chosen
    }
}

/** A confirmed ROM rejection survives app updates/restarts, but not an OS update. */
internal class HotspotCapabilityCache(
    private val platformBuild: String,
    private val read: () -> String?,
    private val write: (String) -> Unit,
) {
    fun isRejected() = read() == platformBuild
    fun markRejected() = write(platformBuild)
}
