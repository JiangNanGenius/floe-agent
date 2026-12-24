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
        private const val PLAYED = "holiday_plays"
    }
}
