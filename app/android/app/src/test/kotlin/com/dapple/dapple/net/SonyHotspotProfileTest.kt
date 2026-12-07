package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class SonyHotspotProfileTest {
    @Test fun rejectedFixedConfigurationIsRememberedAcrossRestartsForTheSamePlatformBuild() {
        var saved: String? = null
        fun cache(build: String) = SonyHotspotCapabilityCache(build, read = { saved }, write = { saved = it })
        assertFalse(cache("rom-build-1").isRejected())
        cache("rom-build-1").markRejected()
        assertTrue(cache("rom-build-1").isRejected())
        assertFalse(cache("rom-build-2").isRejected())
    }

    @Test fun legacyCameraAccessPointIsMigratedAndReusedAcrossStoreInstances() {
        var saved: SonyHotspotCredentials? = null
        val legacy = SonyHotspotCredentials("Existing-Dapple-AP", "old-password")
        fun store() = SonyHotspotProfileStore(
            read = { saved }, write = { saved = it }, legacy = { legacy },
            generate = { error("Must not create a new camera AP") },
        )
        assertSame(legacy, store().loadOrCreate())
        assertSame(legacy, saved)
        assertSame(legacy, store().loadOrCreate())
    }

    @Test fun newInstallationGeneratesAndPersistsExactlyOneIdentity() {
        var saved: SonyHotspotCredentials? = null
        var generated = 0
        val store = SonyHotspotProfileStore(
            read = { saved }, write = { saved = it }, legacy = { null },
            generate = { generated++; SonyHotspotCredentials("Dapple-private", "private-password") },
        )
        val first = store.loadOrCreate()
        assertSame(first, store.loadOrCreate())
        assertEquals(1, generated)
        assertFalse(first.toString().contains(first.password))
        assertFalse(first.toString().contains(first.ssid))
    }

    @Test fun invalidStoredIdentityNeverSilentlyRotatesToANewAccessPoint() {
        var generated = false
        val store = SonyHotspotProfileStore(
            read = { SonyHotspotCredentials("Dapple-existing", "short") },
            write = { error("Must not overwrite existing identity") }, legacy = { null },
            generate = { generated = true; error("Must not rotate") },
        )
        assertThrows(IllegalArgumentException::class.java) { store.loadOrCreate() }
        assertFalse(generated)
    }

    @Test fun persistenceFailurePreventsReturningUnstableCredentials() {
        val store = SonyHotspotProfileStore(
            read = { null }, write = { throw IllegalStateException("Secure storage unavailable") },
            legacy = { null }, generate = { SonyHotspotCredentials("Dapple-new", "new-password") },
        )
        assertThrows(IllegalStateException::class.java) { store.loadOrCreate() }
    }

    @Test fun credentialValidationAndReservationComparisonRequireExactIdentity() {
        val expected = SonyHotspotCredentials("Dapple-stable", "password123")
        assertTrue(expected.matches("Dapple-stable", "password123"))
        assertFalse(expected.matches("Dapple-other", "password123"))
        assertFalse(expected.matches("Dapple-stable", "password124"))
        assertThrows(IllegalArgumentException::class.java) { SonyHotspotCredentials("界".repeat(11), "password123").validated() }
        assertThrows(IllegalArgumentException::class.java) { SonyHotspotCredentials("Dapple", "密碼123456789").validated() }
    }
}
