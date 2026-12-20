// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.delivery

import com.floe.android.isSpaceDeliveryCandidate
import com.floe.android.spaceDeliveriesEntryVisible
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SpaceDeliveryEntryPolicyTest {
    @Test
    fun spaceDeliveryEntryIsBackedByRealStoreAndAcceptsOnlySnapshotOrZipFiles() {
        assertTrue(spaceDeliveriesEntryVisible())
        assertTrue(isSpaceDeliveryCandidate("Bracket.zip", isDirectory = false, isVirtual = false))
        assertTrue(isSpaceDeliveryCandidate("Source.floework", isDirectory = false, isVirtual = false))
        assertTrue(isSpaceDeliveryCandidate("Source.FLOEEDA", isDirectory = false, isVirtual = false))

        assertFalse(isSpaceDeliveryCandidate("folder.zip", isDirectory = true, isVirtual = false))
        assertFalse(isSpaceDeliveryCandidate("virtual.zip", isDirectory = false, isVirtual = true))
        assertFalse(isSpaceDeliveryCandidate("Model.stl", isDirectory = false, isVirtual = false))
        assertFalse(isSpaceDeliveryCandidate("Notes.txt", isDirectory = false, isVirtual = false))
        assertFalse(isSpaceDeliveryCandidate("archive.zip.part", isDirectory = false, isVirtual = false))
    }
}
