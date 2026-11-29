package com.dapple.dapple

import java.net.URI

/** Pure identity rules; no filesystem or Android calls. */
internal object MediaDeletePolicy {
    data class Target(val volume: String, val id: Long) {
        val filesUri: String get() = "content://media/$volume/file/$id"
        val imagesUri: String get() = "content://media/$volume/images/media/$id"
    }

    fun normalizeMediaUri(raw: String?): Target? {
        val uri = try { URI(raw ?: return null) } catch (_: Exception) { return null }
        if (uri.scheme != "content" || uri.authority != "media" || uri.query != null || uri.fragment != null) return null
        val match = Regex("^/([A-Za-z0-9_-]+)/(?:images/media|file)/([0-9]+)$").matchEntire(uri.rawPath ?: return null) ?: return null
        val volume = match.groupValues[1]
        if (volume == "internal" || volume == "picker") return null
        return Target(volume, numericId(match.groupValues[2]) ?: return null)
    }

    fun numericId(raw: String?): Long? = raw?.takeIf { it.matches(Regex("[0-9]+")) }?.toLongOrNull()?.takeIf { it > 0 }

    fun exactAlbumPath(raw: String?): Boolean {
        if (raw == null || raw.contains('\u0000') || raw.contains('\\')) return false
        if (raw.split('/').any { it == "." || it == ".." }) return false
        return raw.matches(Regex("(?:/storage/(?:emulated/[0-9]+|[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4})|/sdcard)/(?:DCIM|Pictures)/.+"))
    }

    fun <T> batches(items: List<T>): List<List<T>> = items.chunked(500)
}
