package com.dapple.dapple

internal data class CameraWifiTarget(val ssid: String, val password: String, val bssid: String?) {
    override fun toString() = "CameraWifiTarget(redacted)"
}
internal data class CameraWifiInfo(val ip: String, val iface: String, val cameraHost: String?)
internal data class CameraWifiOutcome(val leaseId: String? = null, val info: CameraWifiInfo? = null, val error: String? = null)
internal interface CameraWifiCallbacks<N> {
    fun available(network: N)
    fun properties(network: N, info: CameraWifiInfo)
    fun lost(network: N)
    fun unavailable()
}
internal interface CameraWifiBackend<N> {
    fun currentBinding(): N?
    fun bind(network: N?): Boolean
    fun request(target: CameraWifiTarget, callbacks: CameraWifiCallbacks<N>): () -> Unit
}

/** One owned network lease. All calls/callbacks are serialized on the main thread. */
internal class CameraWifiSession<N>(
    private val backend: CameraWifiBackend<N>,
    private val onLost: (leaseId: String, reason: String) -> Unit,
) {
    private var generation = 0
    private var lease: String? = null
    private var target: CameraWifiTarget? = null
    private var originalBinding: N? = null
    private var ownedNetwork: N? = null
    private var info: CameraWifiInfo? = null
    private var pending: ((CameraWifiOutcome) -> Unit)? = null
    private var cancelRequest: (() -> Unit)? = null
    val active get() = lease != null

    fun join(id: String, requested: CameraWifiTarget, result: (CameraWifiOutcome) -> Unit) {
        if (active) {
            result(if (target == requested && info != null) CameraWifiOutcome(lease, info)
                else CameraWifiOutcome(error = "busy"))
            return
        }
        val currentGeneration = ++generation
        lease = id; target = requested; pending = result
        try { originalBinding = backend.currentBinding() }
        catch (_: SecurityException) { end("permission"); return }
        catch (_: Exception) { end("request_failed"); return }
        val callbacks = object : CameraWifiCallbacks<N> {
            private fun current() = generation == currentGeneration && lease == id
            override fun available(network: N) {
                if (!current()) return
                ownedNetwork = network
                try { if (!backend.bind(network)) end("routing") }
                catch (_: Exception) { end("routing") }
            }
            override fun properties(network: N, value: CameraWifiInfo) {
                if (!current() || network != ownedNetwork) return
                val previous = info
                if (previous != null && (previous.ip != value.ip || previous.iface != value.iface)) {
                    end("address_changed")
                    onLost(id, "address_changed")
                    return
                }
                info = value
                val callback = pending; pending = null
                callback?.invoke(CameraWifiOutcome(id, value))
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
        callback?.invoke(CameraWifiOutcome(error = error))
    }
}
