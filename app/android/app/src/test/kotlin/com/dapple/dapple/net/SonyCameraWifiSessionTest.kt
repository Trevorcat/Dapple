package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class SonyCameraWifiSessionTest {
    private class Backend : SonyWifiBackend<String> {
        var binding: String? = "original"
        var cancelled = 0
        var denied = false
        var routeDenied = false
        val callbacks = mutableListOf<SonyWifiCallbacks<String>>()
        override fun currentBinding() = binding
        override fun bind(network: String?): Boolean {
            if (network != null && routeDenied) return false
            binding = network; return true
        }
        override fun request(target: SonyWifiTarget, callbacks: SonyWifiCallbacks<String>): () -> Unit {
            if (denied) throw SecurityException("Do not expose platform messages")
            this.callbacks.add(callbacks)
            return { cancelled++ }
        }
    }
    private val target = SonyWifiTarget("camera", "password123", null)
    private val info = SonyWifiInfo("192.168.122.2", "wlan2", "192.168.122.1")

    @Test fun waitsForBoundNetworkAndItsIpv4PropertiesThenRestoresOriginalRoute() {
        val backend = Backend()
        val session = SonyCameraWifiSession(backend) { _, _ -> }
        var result: SonyWifiOutcome? = null
        session.join("one", target) { result = it }
        backend.callbacks.single().available("camera-network")
        assertEquals("camera-network", backend.binding)
        assertNull(result)
        backend.callbacks.single().properties("other-network", info)
        assertNull(result)
        backend.callbacks.single().properties("camera-network", info)
        assertEquals(info, result!!.info)
        assertEquals("one", result!!.leaseId)
        session.release("one")
        assertEquals("original", backend.binding)
        assertEquals(1, backend.cancelled)
    }

    @Test fun oldCallbacksAndOldLeaseCannotReleaseOrRebindANewerRequest() {
        val backend = Backend()
        val lost = mutableListOf<String>()
        val session = SonyCameraWifiSession(backend) { lease, _ -> lost.add(lease) }
        session.join("old", target) {}
        val old = backend.callbacks.single()
        session.release("old")
        session.join("new", target) {}
        val current = backend.callbacks.last()
        current.available("new-network"); current.properties("new-network", info)
        old.available("old-network"); old.lost("old-network"); session.release("old")
        assertEquals("new-network", backend.binding)
        assertTrue(lost.isEmpty())
        current.lost("new-network")
        assertEquals(listOf("new"), lost)
        assertEquals("original", backend.binding)
    }

    @Test fun cancellationAndTimeoutCompleteOnlyOnceAndIgnoreLateAvailability() {
        for (timedOut in listOf(false, true)) {
            val backend = Backend()
            val session = SonyCameraWifiSession(backend) { _, _ -> }
            val outcomes = mutableListOf<SonyWifiOutcome>()
            session.join("pending", target, outcomes::add)
            val callback = backend.callbacks.single()
            if (timedOut) session.timeout("pending") else session.release()
            callback.available("late"); callback.properties("late", info); callback.unavailable()
            assertEquals(1, outcomes.size)
            assertEquals(if (timedOut) "timeout" else "cancelled", outcomes.single().error)
            assertEquals("original", backend.binding)
            assertEquals(1, backend.cancelled)
        }
    }

    @Test fun connectedIdenticalTargetReusesLeaseButOtherTargetIsRejected() {
        val backend = Backend(); val session = SonyCameraWifiSession(backend) { _, _ -> }
        session.join("one", target) {}
        backend.callbacks.single().available("camera"); backend.callbacks.single().properties("camera", info)
        var reused: SonyWifiOutcome? = null; var refused: SonyWifiOutcome? = null
        session.join("two", target) { reused = it }
        session.join("three", SonyWifiTarget("other", "password123", null)) { refused = it }
        assertEquals("one", reused!!.leaseId)
        assertEquals("busy", refused!!.error)
        assertEquals(1, backend.callbacks.size)
        session.release()
    }

    @Test fun permissionDenialIsRedactedAndDoesNotLeaveAPendingRequest() {
        val backend = Backend().apply { denied = true }
        val session = SonyCameraWifiSession(backend) { _, _ -> }
        var outcome: SonyWifiOutcome? = null
        session.join("denied", target) { outcome = it }
        assertEquals("permission", outcome!!.error)
        assertFalse(session.active)
        assertEquals("original", backend.binding)
    }

    @Test fun releasingCameraDoesNotClobberANewerBindingOwnedByAnotherComponent() {
        val backend = Backend(); val session = SonyCameraWifiSession(backend) { _, _ -> }
        session.join("one", target) {}
        backend.callbacks.single().available("camera")
        backend.binding = "another-component"
        session.release()
        assertEquals("another-component", backend.binding)
    }

    @Test fun unavailableAndFailedRoutingTerminatePendingJoinWithoutWaitingForTimeout() {
        for (routeFailure in listOf(false, true)) {
            val backend = Backend().apply { routeDenied = routeFailure }
            val session = SonyCameraWifiSession(backend) { _, _ -> }
            var result: SonyWifiOutcome? = null
            session.join("one", target) { result = it }
            val callback = backend.callbacks.single()
            if (routeFailure) callback.available("camera") else callback.unavailable()
            assertEquals(if (routeFailure) "routing" else "unavailable", result!!.error)
            assertFalse(session.active)
            assertEquals("original", backend.binding)
            assertEquals(1, backend.cancelled)
        }
    }

    @Test fun changedSourceIpOrInterfaceInvalidatesTheLeaseExactlyOnce() {
        for (changed in listOf(info.copy(ip = "192.168.122.3"), info.copy(iface = "wlan3"))) {
            val backend = Backend(); val events = mutableListOf<Pair<String, String>>()
            val session = SonyCameraWifiSession(backend) { id, reason -> events.add(id to reason) }
            session.join("one", target) {}
            val callback = backend.callbacks.single()
            callback.available("camera"); callback.properties("camera", info)
            callback.properties("camera", changed)
            callback.properties("camera", changed); callback.lost("camera")
            assertEquals(listOf("one" to "address_changed"), events)
            assertEquals("original", backend.binding)
            assertFalse(session.active)
        }
    }

    @Test fun gatewayMayArriveAfterTheSourceAddressWithoutInvalidatingTheLease() {
        val backend = Backend(); val events = mutableListOf<String>()
        val session = SonyCameraWifiSession(backend) { _, reason -> events.add(reason) }
        session.join("one", target) {}
        val callback = backend.callbacks.single()
        callback.available("camera"); callback.properties("camera", info.copy(cameraHost = null))
        callback.properties("camera", info)
        assertTrue(events.isEmpty()); assertTrue(session.active)
        session.release()
    }
}
