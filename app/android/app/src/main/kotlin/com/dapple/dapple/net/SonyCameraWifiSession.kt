package com.dapple.dapple

internal data class SonyWifiTarget(val ssid: String, val password: String, val bssid: String?) {
    override fun toString() = "SonyWifiTarget(redacted)"
}
internal data class SonyWifiInfo(val ip: String, val iface: String, val cameraHost: String?)
internal data class SonyWifiOutcome(val leaseId: String? = null, val info: SonyWifiInfo? = null, val error: String? = null)
internal interface SonyWifiCallbacks<N> {
    fun available(network: N)
    fun properties(network: N, info: SonyWifiInfo)
    fun lost(network: N)
    fun unavailable()
}
internal interface SonyWifiBackend<N> {
    fun currentBinding(): N?
    fun bind(network: N?): Boolean
    fun request(target: SonyWifiTarget, callbacks: SonyWifiCallbacks<N>): () -> Unit
}

/** One owned network lease. All calls/callbacks are serialized on the main thread. */
internal class SonyCameraWifiSession<N>(
    private val backend: SonyWifiBackend<N>,
    private val onLost: (leaseId: String, reason: String) -> Unit,
) {
    private var generation = 0
    private var lease: String? = null
    private var target: SonyWifiTarget? = null
    private var originalBinding: N? = null
    private var ownedNetwork: N? = null
    private var info: SonyWifiInfo? = null
    private var pending: ((SonyWifiOutcome) -> Unit)? = null
    private var cancelRequest: (() -> Unit)? = null
    val active get() = lease != null

    fun join(id: String, requested: SonyWifiTarget, result: (SonyWifiOutcome) -> Unit) {
        if (active) {
            result(if (target == requested && info != null) SonyWifiOutcome(lease, info)
                else SonyWifiOutcome(error = "busy"))
            return
        }
        val currentGeneration = ++generation
        lease = id; target = requested; pending = result
        try { originalBinding = backend.currentBinding() }
        catch (_: SecurityException) { end("permission"); return }
        catch (_: Exception) { end("request_failed"); return }
        val callbacks = object : SonyWifiCallbacks<N> {
            private fun current() = generation == currentGeneration && lease == id
            override fun available(network: N) {
                if (!current()) return
                ownedNetwork = network
                try { if (!backend.bind(network)) end("routing") }
                catch (_: Exception) { end("routing") }
            }
            override fun properties(network: N, value: SonyWifiInfo) {
                if (!current() || network != ownedNetwork) return
                val previous = info
                if (previous != null && (previous.ip != value.ip || previous.iface != value.iface)) {
                    end("address_changed")
                    onLost(id, "address_changed")
                    return
                }
                info = value
                val callback = pending; pending = null
                callback?.invoke(SonyWifiOutcome(id, value))
            }
            override fun lost(network: N) {
                if (!current() || network != ownedNetwork) return
                val connected = info != null
                end("lost")
                if (connected) onLost(id, "lost")
            }
            override fun unavailable() { if (current()) end("unavailable") }
        }
        try {
            val cancel = backend.request(requested, callbacks)
            if (generation == currentGeneration && lease == id) cancelRequest = cancel else cancel()
        } catch (_: SecurityException) { end("permission") }
        catch (_: Exception) { end("request_failed") }
    }

    fun timeout(id: String) { if (lease == id && pending != null) end("timeout") }
    fun release(id: String? = null) { if (id == null || id == lease) end("cancelled") }
    private fun end(error: String) {
        if (!active) return
        generation++
        val callback = pending; pending = null
        val cancel = cancelRequest; cancelRequest = null
        val owned = ownedNetwork; val original = originalBinding
        lease = null; target = null; ownedNetwork = null; originalBinding = null; info = null
        try { cancel?.invoke() } catch (_: Exception) {}
        try {
            if (owned != null && backend.currentBinding() == owned) {
                if (!backend.bind(original)) backend.bind(null)
            }
        } catch (_: Exception) { /* Network disappeared; request is still released. */ }
        callback?.invoke(SonyWifiOutcome(error = error))
    }
}
