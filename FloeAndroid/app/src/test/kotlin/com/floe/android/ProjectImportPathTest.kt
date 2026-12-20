// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import org.junit.Assert.*
import org.junit.Test

class ProjectImportPathTest {
    @Test fun localRelativePath() {
        assertEquals("物料/一版/BOM.csv", ProjectImportPath.resolve("物料/一版", "BOM.csv"))
        assertEquals("README", ProjectImportPath.resolve("", "README"))
        for (folder in listOf("Network", "network/s", "a/../b", "a//b", "/tmp", ".git", "dir/.floe-sync")) {
            assertNull(folder, ProjectImportPath.resolve(folder, "a"))
        }
    }

    @Test fun rejectedNames() {
        for (name in listOf("", " ", "a/b", "..", "A\\B", "x\ny", ".git", "表".repeat(86))) {
            assertNull(name, ProjectImportPath.resolve("", name))
        }
    }

    @Test fun duplicatePreservesExtensionAndExistingEntries() {
        val names = setOf("a.b.csv", "a.b (2).csv", ".ignore")
        assertEquals("a.b (3).csv", ProjectImportPath.suggest("a.b.csv", names))
        assertEquals(".ignore (2)", ProjectImportPath.suggest(".ignore", names))
        assertEquals("new", ProjectImportPath.suggest("new", names))
    }
}
