// SPDX-License-Identifier: MPL-2.0
package com.floe.android.design

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SceneWingScaleTest {
    @Test fun narrowBarKeepsOnlyTheFittingWing() {
        // Representative narrow phone with a wider leading gap and two trailing actions.
        assertTrue(sceneWingScale(240f, 144f, 2.75f) > 0f)
        assertEquals(0f, sceneWingScale(120f, 144f, 2.75f), 0f)
        assertEquals(0f, sceneWingScale(53.99f, 52f, 1f), 0f)
        assertEquals(54f / 165f, sceneWingScale(54f, 52f, 1f), 0f)
    }

    @Test fun bothWingsAlwaysFitTheirOwnGap() {
        for (density in listOf(1f, 1.5f, 2.75f, 3f)) {
            for (room in -10..260) {
                val scale = sceneWingScale(room * density, 48f * density, density)
                if (room < 54) assertEquals(0f, scale, 0f)
                else {
                    assertTrue(scale > 0f)
                    assertTrue(scale * 165f <= minOf(room, 96) * density + .001f)
                    assertTrue(scale * 72f <= 46f * density + .001f)
                }
            }
        }
    }

    @Test fun noPaintingInCollapsedOrInvalidGaps() {
        for (value in listOf(-1f, 0f, Float.NaN, Float.POSITIVE_INFINITY)) {
            assertEquals(0f, sceneWingScale(value, 48f, 1f), 0f)
            assertEquals(0f, sceneWingScale(80f, value, 1f), 0f)
            assertEquals(0f, sceneWingScale(80f, 48f, value), 0f)
        }
        assertEquals(0f, sceneWingScale(96f, 22f, 1f), 0f)
    }
}
