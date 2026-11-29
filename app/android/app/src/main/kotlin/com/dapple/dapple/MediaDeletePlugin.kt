package com.dapple.dapple

import android.app.Activity
import android.app.PendingIntent
import android.app.RecoverableSecurityException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Deletes only verified phone MediaStore rows. Never deletes a filesystem path or a camera/MTP object. */
class MediaDeletePlugin(private val activity: Activity, messenger: BinaryMessenger) {
    private class TargetFailure(message: String) : Exception(message)
    private data class Item(val id: String, val uri: String?, val path: String?, val mediaId: String?)
    private data class Target(val uri: Uri, val ids: List<String>)
    private class Job(val items: List<Item>, val result: MethodChannel.Result) {
        val deleted = linkedSetOf<String>()
        val cancelled = linkedSetOf<String>()
        val failed = linkedMapOf<String, String>()
        var batches = emptyList<List<Target>>()
        var next = 0
        var awaiting = emptyList<Target>()
        fun unfinished() = items.map { it.id }.filter { it !in deleted && it !in cancelled && it !in failed }
        fun response() = mapOf("deleted" to deleted.toList(), "cancelled" to cancelled.toList(), "failed" to failed.toMap())
    }

    private val channel = MethodChannel(messenger, "dapple/delete")
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val resolver = activity.applicationContext.contentResolver
    private var pending: Job? = null // all job state and channel replies belong to the main thread
    @Volatile private var disposed = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "deleteMedia") {
                result.notImplemented()
            } else if (disposed) {
                result.error("disposed", "页面已关闭", null)
            } else if (pending != null) {
                result.error("busy", "正在等待相册删除结果", null)
            } else {
                val rows = (call.arguments as? Map<*, *>)?.get("items") as? List<*>
                val items = rows?.mapNotNull { row ->
                    val m = row as? Map<*, *> ?: return@mapNotNull null
                    val id = (m["id"] as? String)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                    if (listOf("uri", "path", "mediaId").any { m[it] != null && m[it] !is String }) return@mapNotNull null
                    Item(id, m["uri"] as? String, m["path"] as? String, m["mediaId"] as? String)
                }
                if (items == null || items.size != rows.size || items.map { it.id }.distinct().size != items.size) {
                    result.error("arguments", "照片列表无效或包含重复标识", null)
                } else {
                    val job = Job(items, result)
                    pending = job
                    resolve(job)
                }
            }
        }
    }

    private fun resolve(job: Job) {
        io.execute {
            val found = linkedMapOf<Uri, MutableList<String>>()
            val errors = linkedMapOf<String, String>()
            for (item in job.items) {
                if (disposed) return@execute
                try {
                    found.getOrPut(resolveItem(item)) { mutableListOf() }.add(item.id)
                } catch (e: Exception) {
                    errors[item.id] = errorMessage(e, "无法找到对应的相册原图")
                }
            }
            main.post {
                if (!active(job)) return@post
                job.failed.putAll(errors)
                val targets = found.map { (uri, ids) -> Target(uri, ids) }
                job.batches = if (Build.VERSION.SDK_INT >= 30) MediaDeletePolicy.batches(targets) else targets.map { listOf(it) }
                advance(job)
            }
        }
    }

    /** Resolves one exact row, preserving its storage volume. Picker IDs are never guessed. Runs on IO. */
    private fun resolveItem(item: Item): Uri {
        val mediaId = item.mediaId?.let {
            MediaDeletePolicy.numericId(it) ?: throw TargetFailure("相册原图标识无效")
        }
        var row = MediaDeletePolicy.normalizeMediaUri(item.uri)
        if (row == null && item.uri != null && Build.VERSION.SDK_INT >= 29) {
            val supplied = Uri.parse(item.uri)
            if (supplied.scheme == "content" && supplied.authority in setOf(
                    "com.android.externalstorage.documents", "com.android.providers.media.documents")) {
                row = MediaDeletePolicy.normalizeMediaUri(MediaStore.getMediaUri(activity.applicationContext, supplied)?.toString())
            }
        }
        if (row != null && mediaId != null && row.id != mediaId) throw TargetFailure("相册原图标识不一致")
        if (row == null && mediaId != null) row = MediaDeletePolicy.Target("external", mediaId)
        val queryUri: Uri
        val selection: String?
        val args: Array<String>?
        if (row != null) {
            queryUri = Uri.parse(row.filesUri)
            selection = null
            args = null
        } else {
            if (!MediaDeletePolicy.exactAlbumPath(item.path)) throw TargetFailure("无法定位对应的手机相册原图")
            queryUri = MediaStore.Files.getContentUri("external")
            selection = "${MediaStore.MediaColumns.DATA} = ?"
            args = arrayOf(item.path!!)
        }
        val columns = arrayOf(MediaStore.MediaColumns._ID, MediaStore.Files.FileColumns.MEDIA_TYPE,
            MediaStore.MediaColumns.MIME_TYPE, MediaStore.MediaColumns.VOLUME_NAME)
        val cursor = resolver.query(queryUri, columns, selection, args, null)
            ?: throw IllegalStateException("无法查询相册原图")
        return cursor.use { c ->
            if (c.count != 1 || !c.moveToFirst()) throw TargetFailure("未找到唯一对应的相册原图")
            val id = c.getLong(0)
            val type = c.getInt(1)
            val mime = c.getString(2).orEmpty()
            if (type != MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE && !mime.startsWith("image/")) {
                throw TargetFailure("对应的相册条目不是照片")
            }
            val volume = c.getString(3) ?: throw IllegalStateException("无法确认相册原图所在存储")
            val normalized = MediaDeletePolicy.normalizeMediaUri("content://media/$volume/images/media/$id")
                ?: throw TargetFailure("相册原图地址无效")
            Uri.parse(normalized.imagesUri)
        }
    }

    private fun advance(job: Job) {
        if (!active(job)) return
        if (job.next >= job.batches.size) {
            finish(job)
            return
        }
        val batch = job.batches[job.next++]
        if (Build.VERSION.SDK_INT >= 30) {
            // Constructing a request can involve provider IO too; only launch its UI on the main thread.
            io.execute {
                try {
                    if (disposed) return@execute
                    val request = MediaStore.createDeleteRequest(resolver, batch.map { it.uri })
                    main.post { if (active(job)) launch(job, batch, request) }
                } catch (e: Exception) {
                    main.post { if (active(job)) { fail(job, batch, errorMessage(e, "无法请求删除相册原图")); advance(job) } }
                }
            }
        } else {
            deleteLegacy(job, batch.single(), authorized = false)
        }
    }

    private fun launch(job: Job, batch: List<Target>, request: PendingIntent) {
        job.awaiting = batch
        try {
            @Suppress("DEPRECATION")
            activity.startIntentSenderForResult(request.intentSender, REQUEST, null, 0, 0, 0)
        } catch (e: Exception) {
            job.awaiting = emptyList()
            fail(job, batch, errorMessage(e, "无法打开系统删除确认"))
            advance(job)
        }
    }

    @Suppress("UNUSED_PARAMETER")
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST) return false
        val job = pending ?: return true
        val batch = job.awaiting
        if (batch.isEmpty()) return true
        job.awaiting = emptyList()
        if (resultCode != Activity.RESULT_OK) {
            // Cancelling stops remaining batches rather than repeatedly prompting for the same user action.
            job.cancelled.addAll(job.unfinished())
            finish(job)
        } else if (Build.VERSION.SDK_INT >= 30) {
            // The system has already performed deletion before RESULT_OK. Do not delete a second time.
            io.execute {
                val errors = linkedMapOf<String, String>()
                for (target in batch) {
                    if (disposed) return@execute
                    try {
                        if (exists(target.uri)) target.ids.forEach { errors[it] = "系统未删除这张相册原图" }
                    } catch (e: Exception) {
                        target.ids.forEach { errors[it] = errorMessage(e, "无法确认相册原图是否已删除") }
                    }
                }
                main.post {
                    if (!active(job)) return@post
                    for (target in batch) for (id in target.ids) {
                        if (id in errors) job.failed[id] = errors.getValue(id) else job.deleted.add(id)
                    }
                    advance(job)
                }
            }
        } else {
            deleteLegacy(job, batch.single(), authorized = true)
        }
        return true
    }

    private fun deleteLegacy(job: Job, target: Target, authorized: Boolean) {
        io.execute {
            try {
                if (disposed) return@execute
                val count = resolver.delete(target.uri, null, null)
                val done = count == 1 && !exists(target.uri)
                main.post {
                    if (!active(job)) return@post
                    if (done) job.deleted.addAll(target.ids) else fail(job, listOf(target), "未能删除对应的相册原图")
                    advance(job)
                }
            } catch (e: Exception) {
                main.post {
                    if (!active(job)) return@post
                    if (Build.VERSION.SDK_INT == 29 && e is RecoverableSecurityException && !authorized) {
                        launch(job, listOf(target), e.userAction.actionIntent)
                    } else {
                        fail(job, listOf(target), errorMessage(e, "删除相册原图失败"))
                        advance(job)
                    }
                }
            }
        }
    }

    private fun exists(uri: Uri): Boolean = resolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)?.use { it.moveToFirst() }
        ?: throw IllegalStateException("无法查询相册原图")

    private fun errorMessage(e: Exception, fallback: String): String = when (e) {
        is SecurityException -> "没有访问或删除相册原图的权限"
        is TargetFailure -> e.message ?: fallback
        else -> fallback
    }

    private fun active(job: Job) = !disposed && pending === job
    private fun fail(job: Job, targets: List<Target>, message: String) {
        targets.flatMap { it.ids }.forEach { job.failed[it] = message }
    }
    private fun finish(job: Job) {
        if (pending !== job) return
        pending = null
        job.result.success(job.response())
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        pending?.let { job ->
            job.unfinished().forEach { job.failed[it] = "页面已关闭，无法确认删除结果" }
            finish(job)
        }
        channel.setMethodCallHandler(null)
        io.shutdownNow()
    }

    companion object { private const val REQUEST = 7435 }
}
