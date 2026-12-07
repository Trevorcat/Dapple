package com.dapple.dapple

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.net.Uri
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.File
import java.io.InputStream
import java.security.MessageDigest

/** MediaStore owns the final name and keeps the row hidden from USB and the gallery until the upload completes. */
class CameraOriginals(private val context: Context) {
    companion object {
        const val DIRECTORY = "DCIM/Dapple/Originals/"
        private val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    }

    val root = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DCIM), "Dapple/Originals")
    private val resolver get() = context.contentResolver

    data class Row(val file: File, val uri: String, val bytes: Long, val modified: Long) {
        fun map() = mapOf("path" to file.path, "uri" to uri, "name" to file.name, "size" to bytes, "modifiedMs" to modified)
    }

    fun rows(): List<Row> {
        val out = mutableListOf<Row>()
        resolver.query(collection, arrayOf("_id", "_data", "_size", "date_added"),
            "relative_path LIKE ? AND is_pending=0 AND owner_package_name=?", arrayOf("$DIRECTORY%", context.packageName),
            "date_added ASC, _id ASC")?.use { c ->
            while (c.moveToNext()) out.add(Row(File(c.getString(1)), ContentUris.withAppendedId(collection, c.getLong(0)).toString(),
                c.getLong(2), c.getLong(3) * 1000))
        }
        return out
    }

    fun receive(target: File, input: InputStream, progress: (Long) -> Unit = {}): Row {
        val relative = target.canonicalFile.relativeTo(root.canonicalFile)
        require(relative.path.isNotEmpty() && relative.noneHidden()) { "Invalid original path" }
        val ext = target.extension.lowercase(java.util.Locale.ROOT)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: when (ext) {
            "arw" -> "image/x-sony-arw"
            "raf" -> "image/x-fuji-raf"
            "cr3" -> "image/x-canon-cr3"
            "cr2" -> "image/x-canon-cr2"
            "nef" -> "image/x-nikon-nef"
            "orf" -> "image/x-olympus-orf"
            "rw2" -> "image/x-panasonic-rw2"
            else -> error("Unsupported camera file: .$ext")
        }
        require(mime.startsWith("image/")) { "Expected a photo" }
        val values = ContentValues().apply {
            put("_display_name", target.name)
            put("mime_type", mime)
            put("relative_path", DIRECTORY + (relative.parent?.let { "$it/" } ?: ""))
            put("is_pending", 1)
        }
        val uri = requireNotNull(resolver.insert(collection, values))
        try {
            var bytes = 0L
            requireNotNull(resolver.openOutputStream(uri)).use { output ->
                val buffer = ByteArray(256 * 1024)
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    output.write(buffer, 0, n)
                    bytes += n
                    progress(bytes)
                }
            }
            require(bytes > 0) { "Empty original" }
            values.clear()
            values.put("is_pending", 0)
            check(resolver.update(uri, values, null, null) == 1)
            val file = resolver.query(uri, arrayOf("_data"), null, null, null)!!.use { c ->
                check(c.moveToFirst())
                File(c.getString(0))
            }
            return Row(file, uri.toString(), bytes, System.currentTimeMillis())
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
    }

    private fun File.noneHidden() = path.split(File.separatorChar).none { it.startsWith(".") }

    // On an interrupted upgrade, reuse only an existing byte-identical item from this app.
    fun legacyFiles(): List<File> {
        val legacy = File(context.filesDir, "ftp_inbox")
        if (!legacy.isDirectory) return emptyList()
        return legacy.walkTopDown().filter { it.isFile && it.relativeTo(legacy).noneHidden() }.toList()
    }

    fun migrateLegacy(paths: List<String>): List<Map<String, Any>> {
        val legacy = File(context.filesDir, "ftp_inbox")
        val known = rows().toMutableList()
        val migrated = mutableListOf<Map<String, Any>>()
        for (path in paths) {
            val old = File(path).canonicalFile
            require(old.path.startsWith(legacy.canonicalPath + File.separator))
            if (!old.isFile) continue
            val target = File(root, old.relativeTo(legacy).path)
            try {
                val sourceHash = old.inputStream().use(::digest)
                fun matches(row: Row) = resolver.openInputStream(Uri.parse(row.uri))?.use(::digest)?.contentEquals(sourceHash) == true
                val existing = known.firstOrNull { it.file.parent == target.parent && it.bytes == old.length() &&
                    (it.file.name == target.name || it.file.nameWithoutExtension.startsWith(target.nameWithoutExtension + " (") &&
                        it.file.extension == target.extension) && matches(it) }
                val row = existing ?: old.inputStream().use { receive(target, it) }.also {
                    check(matches(it)) { "Copy verification failed" }
                    known.add(it)
                }
                migrated.add(row.map() + ("old" to old.path))
            } catch (e: Exception) {
                android.util.Log.w("DappleFtp", "Keeping legacy original ${old.name}", e)
            }
        }
        return migrated
    }

    private fun digest(input: InputStream): ByteArray {
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(256 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            hash.update(buffer, 0, n)
        }
        return hash.digest()
    }
}
