// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import android.content.SharedPreferences
import java.time.LocalDate

/** Local appearance state only. Keep recent days across a time-zone round trip.
 * Invoked on the main thread, after the image is ready in a visible window. */
internal class HolidaySettings(private val prefs: SharedPreferences) {
    val enabled: Boolean
        get() = try { prefs.getBoolean(ENABLED, true) } catch (_: ClassCastException) { false }

    fun setEnabled(value: Boolean) = prefs.edit().putBoolean(ENABLED, value).apply()

    var ambient: String
        get() = try { prefs.getString("theme_ambient", "auto")?.takeIf { it in ambientKeys } ?: "auto" }
                catch (_: ClassCastException) { "none" }
        set(value) {
            require(value in ambientKeys)
            prefs.edit().putString("theme_ambient", value).apply()
        }

    val daily: String
        get() = try { prefs.getString(DAILY, ORIGINAL) ?: ORIGINAL } catch (_: ClassCastException) { ORIGINAL }

    fun select(key: String, covered: Boolean) {
        val edit = prefs.edit().putString(DAILY, key)
        if (covered) edit.putBoolean(ENABLED, false)
        edit.apply()
    }

    fun claimFirstPlay(day: LocalDate): Boolean {
        if (!enabled) return false
        val key = day.toString()
        val previous = try {
            prefs.getString(PLAYED, null)?.split(',').orEmpty()
        } catch (_: ClassCastException) {
            return false
        }
        if (key in previous) return false
        prefs.edit().putString(PLAYED, (previous.takeLast(31) + key).joinToString(",")).apply()
        return true
    }

    companion object {
        const val ENABLED = "holiday_effects"
        private const val DAILY = "daily_theme"
        private const val PLAYED = "holiday_plays"
    }
}
