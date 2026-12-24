// SPDX-License-Identifier: MPL-2.0
package com.floe.android.feature.workbench

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class VideoFrameAspectTest {
    private val normal = GenerationParameterContract(
        aspectRatios = listOf("16:9", "9:16", "adaptive"), supportsFirstFrame = true,
    )
    private val automatic = normal.copy(adaptiveFirstFrame = true)

    @Test
    fun oldContractAndNoFirstFrameKeepManualAspect() {
        assertNull(normal.videoAspect(null, "frame"))
        assertNull(automatic.copy(supportsFirstFrame = false).videoAspect(null, "frame"))
        assertNull(automatic.videoAspect(null, null))
        assertEquals("adaptive", automatic.videoAspect(null, "frame"))
    }

    @Test
    fun implicitFirstFrameOmitsUnsupportedRatio() {
        val implicit = automatic.copy(aspectRatios = listOf("16:9", "9:16"))
        assertEquals(true, implicit.aspectFollowsFrame("frame"))
        assertNull(implicit.videoAspect("16:9", "frame"))
        assertEquals("16:9", implicit.videoAspect("16:9", null))
    }

    @Test
    fun removingFrameAndReturningToRouteRestoresItsOwnChoice() {
        val choices = mapOf("a" to "9:16", "b" to "16:9")
        fun current(route: String, params: GenerationParameterContract, frame: String?) =
            params.videoAspect(params.preferredVideoAspect(choices[route]), frame)
        assertEquals("9:16", current("a", automatic, null))
        assertEquals("adaptive", current("a", automatic, "frame"))
        assertEquals("16:9", current("b", normal, "frame"))
        assertEquals("9:16", current("a", automatic, null))
        assertEquals("1:1", current("a", normal.copy(aspectRatios = listOf("1:1")), null))
        assertEquals("9:16", choices["a"])
    }
}
