package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class HotspotProfileTest {
    @Test fun rejectedFixedConfigurationIsRememberedAcrossRestartsForTheSamePlatformBuild() {
        var saved: String? = null
        fun cache(build: String) = HotspotCapabilityCache(build, read = { saved }, write = { saved = it })
        assertFalse(cache("rom-build-1").isRejected())
        cache("rom-build-1").markRejected()
        assertTrue(cache("rom-build-1").isRejected())
        assertFalse(cache("rom-build-2").isRejected())
    }

    @Test fun legacyCameraAccessPointIsMigratedAndReusedAcrossStoreInstances() {
        var saved: HotspotCredentials? = null
        val legacy = HotspotCredentials("Existing-Dapple-AP", "old-password")
        fun store() = HotspotProfileStore(
            read = { saved }, write = { saved = it }, legacy = { legacy },
            generate = { error("Must not create a new camera AP") },
        )
        assertSame(legacy, store().loadOrCreate())
        assertSame(legacy, saved)
        assertSame(legacy, store().loadOrCreate())
    }

    @Test fun identityStoredUnderTheFirstReleasesKeyIsCopiedToTheCurrentKeyOnce() {
        var saved: HotspotCredentials? = null
        val old = HotspotCredentials("Dapple-from-first-release", "old-password")
        var writes = 0
        fun store() = HotspotProfileStore(
            read = { saved }, write = { saved = it; writes++ }, legacy = { error("Must prefer the previous key") },
            previous = { old }, generate = { error("Must not create a new AP") },
        )
        assertSame(old, store().loadOrCreate())
        assertSame(old, saved)
        assertSame(old, store().loadOrCreate())
        assertEquals(1, writes)
    }

    @Test fun newInstallationGeneratesAndPersistsExactlyOneIdentity() {
        var saved: HotspotCredentials? = null
        var generated = 0
        val store = HotspotProfileStore(
            read = { saved }, write = { saved = it }, legacy = { null },
            generate = { generated++; HotspotCredentials("Dapple-private", "private-password") },
        )
        val first = store.loadOrCreate()
        assertSame(first, store.loadOrCreate())
        assertEquals(1, generated)
        assertFalse(first.toString().contains(first.password))
        assertFalse(first.toString().contains(first.ssid))
    }

    @Test fun invalidStoredIdentityNeverSilentlyRotatesToANewAccessPoint() {
        var generated = false
        val store = HotspotProfileStore(
            read = { HotspotCredentials("Dapple-existing", "short") },
            write = { error("Must not overwrite existing identity") }, legacy = { null },
            generate = { generated = true; error("Must not rotate") },
        )
        assertThrows(IllegalArgumentException::class.java) { store.loadOrCreate() }
        assertFalse(generated)
    }

    @Test fun persistenceFailurePreventsReturningUnstableCredentials() {
        val store = HotspotProfileStore(
            read = { null }, write = { throw IllegalStateException("Secure storage unavailable") },
            legacy = { null }, generate = { HotspotCredentials("Dapple-new", "new-password") },
        )
        assertThrows(IllegalStateException::class.java) { store.loadOrCreate() }
    }

    @Test fun credentialValidationAndReservationComparisonRequireExactIdentity() {
        val expected = HotspotCredentials("Dapple-stable", "password123")
        assertTrue(expected.matches("Dapple-stable", "password123"))
        assertFalse(expected.matches("Dapple-other", "password123"))
        assertFalse(expected.matches("Dapple-stable", "password124"))
        assertThrows(IllegalArgumentException::class.java) { HotspotCredentials("界".repeat(11), "password123").validated() }
        assertThrows(IllegalArgumentException::class.java) { HotspotCredentials("Dapple", "密碼123456789").validated() }
    }
}
