package com.dapple.dapple

/** An install's fixed AP identity; never include its values in diagnostics. */
internal class SonyHotspotCredentials(val ssid: String, val password: String) {
    fun validated(): SonyHotspotCredentials {
        require(ssid.toByteArray(Charsets.UTF_8).size in 1..32 && !ssid.contains('\u0000')) { "Invalid fixed hotspot SSID" }
        require(password.length in 8..63 && password.all { it.code in 0x20..0x7e }) { "Invalid fixed hotspot password" }
        return this
    }
    fun matches(actualSsid: String?, actualPassword: String?) = ssid == actualSsid && password == actualPassword
    override fun toString() = "SonyHotspotCredentials(redacted)"
}

/** Persist before starting an AP. Corrupt/unreadable storage must never rotate it. */
internal class SonyHotspotProfileStore(
    private val read: () -> SonyHotspotCredentials?,
    private val write: (SonyHotspotCredentials) -> Unit,
    private val legacy: () -> SonyHotspotCredentials?,
    private val generate: () -> SonyHotspotCredentials,
) {
    fun loadOrCreate(): SonyHotspotCredentials {
        read()?.let { return it.validated() }
        val chosen = (legacy() ?: generate()).validated()
        write(chosen)
        return chosen
    }
}

/** A confirmed ROM rejection survives app updates/restarts, but not an OS update. */
internal class SonyHotspotCapabilityCache(
    private val platformBuild: String,
    private val read: () -> String?,
    private val write: (String) -> Unit,
) {
    fun isRejected() = read() == platformBuild
    fun markRejected() = write(platformBuild)
}
