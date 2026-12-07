package com.dapple.dapple

import android.content.Context
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The system theme seed for the app's accent (docs/design/ui/color.md 1.2), channel `dapple/theme`, call `seed`.
 *
 * Android 12+ (API 31): the current dynamic-colour accent, `android.R.color.system_accent1_500` (the tone-50 swatch of the
 * system's primary palette), as an ARGB int. Below API 31, or if the read fails, null: Dart then uses the default seed.
 * The value follows the wallpaper, so Dart re-reads it on resume and on platform-setting changes. Resources are read through the
 * application context's current configuration; a configuration change recreates the activity, which the app observes by resuming.
 */
class ThemeSeedPlugin(private val context: Context, messenger: BinaryMessenger) {
    init {
        MethodChannel(messenger, "dapple/theme").setMethodCallHandler { call, result ->
            if (call.method != "seed") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            result.success(read())
        }
    }

    private fun read(): Int? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        return try {
            context.resources.getColor(android.R.color.system_accent1_500, context.theme)
        } catch (e: Exception) {
            null
        }
    }
}
