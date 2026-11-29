package com.dapple.dapple

import org.junit.Assert.*
import org.junit.Test

class MediaDeletePolicyTest {
    @Test fun standardRowsNormalizeToImagesWithoutLosingVolume() {
        val row = MediaDeletePolicy.normalizeMediaUri("content://media/0123-4567/file/42")!!
        assertEquals("content://media/0123-4567/images/media/42", row.imagesUri)
        assertEquals(row, MediaDeletePolicy.normalizeMediaUri(row.imagesUri))
        assertEquals(42L, row.id)
    }

    @Test fun rejectsNonRowsPickerUrisAndCameraDocuments() {
        for (uri in listOf("content://media/external/images/media", "content://media/external/images/media/0",
            "content://media/external/images/media/-1", "content://media/external/images/media/4?x=1",
            "content://media/external/video/media/4", "content://media/picker/0/com.android.providers.media.photopicker/media/4",
            "content://com.android.externalstorage.documents/document/1234%3ADCIM%2Fa.jpg", "file:///sdcard/DCIM/a.jpg")) {
            assertNull(uri, MediaDeletePolicy.normalizeMediaUri(uri))
        }
    }

    @Test fun mediaIdsAreStrictPositiveNumbers() {
        assertEquals(7L, MediaDeletePolicy.numericId("7"))
        for (id in listOf("ms:7", "0", "-1", "7.jpg", " 7", "9223372036854775808")) {
            assertNull(id, MediaDeletePolicy.numericId(id))
        }
    }

    @Test fun onlyExactSharedAlbumPathsCanBeLookedUp() {
        assertTrue(MediaDeletePolicy.exactAlbumPath("/storage/emulated/0/DCIM/Camera/photo.ARW"))
        assertTrue(MediaDeletePolicy.exactAlbumPath("/sdcard/Pictures/photo.jpg"))
        for (path in listOf("photo.jpg", "/data/user/0/com.dapple.dapple/cache/photo.jpg",
            "/storage/emulated/0/DCIM/../private.jpg", "/mnt/media_rw/card/photo.jpg", "/storage/emulated/0/Download/photo.jpg")) {
            assertFalse(path, MediaDeletePolicy.exactAlbumPath(path))
        }
    }

    @Test fun approvalBatchesNeverExceedFiveHundred() {
        val rows = (1..1001).toList()
        val batches = MediaDeletePolicy.batches(rows)
        assertEquals(listOf(500, 500, 1), batches.map { it.size })
        assertEquals(rows, batches.flatten())
        assertTrue(MediaDeletePolicy.batches(emptyList<Int>()).isEmpty())
    }
}
