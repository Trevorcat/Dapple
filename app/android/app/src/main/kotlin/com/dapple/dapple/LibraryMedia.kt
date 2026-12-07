package com.dapple.dapple

import android.app.Activity
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

/** All writes are item-specific MediaStore consent requests. No filesystem deletion or update fallback. */
class LibraryMedia(private val activity: Activity, private val io: Executor) {
    private val resolver get() = activity.contentResolver
    private var pending: MethodChannel.Result? = null
    private val requestCode = 8831
    private data class Row(val uri: Uri, val name: String, val path: String?)
    private data class Item(val uri: Uri, val name: String, val relativePath: String, val trashed: Boolean)

    fun result(code: Int, outcome: Int): Boolean {
        if (code != requestCode) return false
        pending?.success(if (outcome == Activity.RESULT_OK) "ok" else "cancelled")
        pending = null
        return true
    }

    private fun rows(call: MethodCall) = call.argument<List<Map<String,String?>>>("rows").orEmpty().map {
        val u = Uri.parse(requireNotNull(it["uri"]))
        require(u.scheme == "content" && u.authority == MediaStore.AUTHORITY && ContentUris.parseId(u) > 0)
        Row(u, requireNotNull(it["name"]), it["path"])
    }

    // Use the collection and the actual volume of the image, even for older records stored as external/file/<id>.
    private fun lookup(rows: List<Row>): Map<Long,Item> {
        val result = mutableMapOf<Long,Item>()
        val base = MediaStore.Files.getContentUri("external")
        for (chunk in rows.chunked(500)) {
            val ids = chunk.map { ContentUris.parseId(it.uri).toString() }
            val args = Bundle().apply {
                putString(ContentResolver.QUERY_ARG_SQL_SELECTION, "_id IN (" + ids.joinToString(",") { "?" } + ")")
                putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, ids.toTypedArray())
                if (Build.VERSION.SDK_INT >= 30) putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_INCLUDE)
            }
            val cols = mutableListOf("_id","volume_name","_display_name","relative_path","media_type")
            if (Build.VERSION.SDK_INT >= 30) cols.add("is_trashed")
            requireNotNull(resolver.query(base, cols.toTypedArray(), args, null)).use { c ->
                while (c.moveToNext()) {
                    val id = c.getLong(0)
                    val collection = when (c.getInt(4)) {
                        MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE -> MediaStore.Images.Media.getContentUri(c.getString(1))
                        MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO -> MediaStore.Video.Media.getContentUri(c.getString(1))
                        else -> MediaStore.Files.getContentUri(c.getString(1))
                    }
                    result[id] = Item(ContentUris.withAppendedId(collection,id), c.getString(2).orEmpty(),
                        c.getString(3).orEmpty(), Build.VERSION.SDK_INT >= 30 && c.getInt(5) != 0)
                }
            }
        }
        return result
    }

    fun handle(call: MethodCall, reply: MethodChannel.Result) {
        val read = call.method == "libraryStates"
        if (!read && Build.VERSION.SDK_INT < 30) { reply.success("unsupported"); return }
        if (!read && pending != null) { reply.error("busy","Media request pending",null); return }
        if (!read) pending = reply
        io.execute {
            try {
                val rows = rows(call)
                val found = lookup(rows)
                if (read) {
                    val states = rows.associate { row ->
                        val item = found[ContentUris.parseId(row.uri)]
                        // An absent row is conclusive only on mounted primary storage with full image access.
                        val full = if (Build.VERSION.SDK_INT >= 33) android.Manifest.permission.READ_MEDIA_IMAGES else android.Manifest.permission.READ_EXTERNAL_STORAGE
                        val primary = row.path?.startsWith("/storage/emulated/") == true || row.path?.startsWith("/sdcard/") == true
                        val state = when {
                            item == null && primary && activity.checkSelfPermission(full) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                                android.os.Environment.getExternalStorageState() == android.os.Environment.MEDIA_MOUNTED -> "gone"
                            item == null -> "unknown"
                            item.trashed -> "trashed"
                            else -> "active"
                        }
                        row.uri.toString() to state
                    }
                    activity.runOnUiThread { reply.success(states) }
                } else if (Build.VERSION.SDK_INT >= 30) {
                    val on = call.argument<Boolean>("on") == true
                    val op = call.argument<String>("operation")
                    val targets = rows.map { row ->
                        val item = requireNotNull(found[ContentUris.parseId(row.uri)])
                        require(item.name == row.name || (op == "trash" && !on && item.trashed))
                        require(!item.relativePath.trim('/').startsWith("Pictures/Dapple/") && item.relativePath.trim('/') != "Pictures/Dapple")
                        item.uri
                    }.distinct()
                    require(targets.isNotEmpty())
                    val consent = when (op) {
                        "trash" -> MediaStore.createTrashRequest(resolver, targets, on)
                        "favourite" -> MediaStore.createFavoriteRequest(resolver, targets, on)
                        else -> error("Unknown media operation")
                    }
                    activity.runOnUiThread {
                        try { activity.startIntentSenderForResult(consent.intentSender, requestCode, null, 0, 0, 0) }
                        catch (e: Exception) { pending = null; reply.error("media",e.message,null) }
                    }
                }
            } catch (e: Exception) {
                activity.runOnUiThread { if (!read) pending = null; reply.error("media",e.message,null) }
            }
        }
    }
}
