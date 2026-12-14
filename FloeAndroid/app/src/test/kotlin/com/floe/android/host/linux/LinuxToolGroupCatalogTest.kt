// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * Focused JVM regressions for [LinuxToolGroupCatalog] (mirrors the iOS
 * `TaskEnvironmentOwnershipTests` contract plus Android PRoot adaptations).
 */
class LinuxToolGroupCatalogTest {

    @Test fun fiveGroupsMatchTheReviewedPackageAndCommandContract() {
        assertEquals(LinuxToolGroup.entries.size, 5)
        assertEquals(listOf("git", "curl", "wget", "less", "procps"), LinuxToolGroup.BASICS.aptPackages)
        assertEquals(listOf("git", "curl", "wget", "less", "ps", "top"), LinuxToolGroup.BASICS.verifyCommands)
        assertEquals(listOf("build-essential", "cmake", "pkg-config"), LinuxToolGroup.DEVELOPMENT.aptPackages)
        assertEquals(listOf("gcc", "g++", "make", "cmake", "pkg-config"), LinuxToolGroup.DEVELOPMENT.verifyCommands)
        assertEquals(
            listOf("python3-scipy", "python3-pandas", "python3-pil", "python3-requests", "python3-aiohttp"),
            LinuxToolGroup.SCIENCE.aptPackages,
        )
        assertEquals(listOf("scipy", "pandas", "Pillow", "requests", "aiohttp"), LinuxToolGroup.SCIENCE.pythonDistributions)
        assertEquals(listOf("scipy", "pandas", "PIL", "requests", "aiohttp"), LinuxToolGroup.SCIENCE.verifyCommands)
        assertEquals(listOf("ffmpeg", "v4l-utils"), LinuxToolGroup.MULTIMEDIA.aptPackages)
        assertEquals(listOf("ffmpeg", "ffprobe", "v4l2-ctl"), LinuxToolGroup.MULTIMEDIA.verifyCommands)
        assertEquals(listOf("mesa-utils", "vulkan-tools"), LinuxToolGroup.GRAPHICS.aptPackages)
        assertEquals(listOf("glxinfo", "vulkaninfo"), LinuxToolGroup.GRAPHICS.verifyCommands)
        assertEquals(listOf("python3-scipy", "python3-pil"), LinuxToolGroup.SCIENCE.aptPackagesFor(listOf("scipy", "Pillow")))
        assertTrue(LinuxToolGroup.DEVELOPMENT.aptPackages.contains("build-essential"))
        assertTrue(LinuxToolGroup.MULTIMEDIA.verifyCommands.contains("ffprobe"))
        assertTrue(LinuxToolGroup.GRAPHICS.verifyCommands.contains("glxinfo"))
    }

    @Test fun dpkgInventoryParsesVersionsSizesAndToleratesMissingPackages() {
        val output = "git\t1:2.39.5-0+deb12u1\tii \t40960\r\n" +
            "curl\t8.14.1-2\tinstall ok installed\t1200\r\n" +
            "less\t590-2\trc \t900\r\n" +
            "inventory-end\r\n"
        val parsed = LinuxToolGroupCatalog.parseInventory(
            output, setOf("git", "curl", "less", "wget"), installedSizeInKiB = true,
        )
        assertNotNull(parsed)
        parsed!!
        assertEquals("1:2.39.5-0+deb12u1", parsed["git"]?.version)
        assertEquals(40_960L * 1024L, parsed["git"]?.sizeBytes)
        assertEquals("8.14.1-2", parsed["curl"]?.version)
        assertEquals(1_228_800L, parsed["curl"]?.sizeBytes)
        assertFalse("rc (config-only) is not installed", parsed.containsKey("less"))
        assertFalse(parsed.containsKey("wget"))
    }

    @Test fun pythonInventoryUsesByteSizesWithoutKiBMultiplication() {
        val output = "scipy\t1.10.1\tinstall ok installed\t83886080\ninventory-end\n"
        val parsed = LinuxToolGroupCatalog.parseInventory(
            output, setOf("scipy", "Pillow"), installedSizeInKiB = false,
        )!!
        assertEquals(83_886_080L, parsed["scipy"]?.sizeBytes)
        assertNull(parsed["Pillow"])
    }

    @Test fun truncatedOrForeignInventoryFailsClosedInsteadOfReportingMissing() {
        assertNull(LinuxToolGroupCatalog.parseInventory("git\t1:2.47\tii \t100\n", setOf("git"), true))
        assertNull(LinuxToolGroupCatalog.parseInventory("dpkg: error\n", setOf("git"), true))
        val oversized = "x".repeat(97)
        val control = "1.0\u0007bad"
        val parsed = LinuxToolGroupCatalog.parseInventory(
            "foreign\t9.9\tii \t10\ngit\t$oversized\tii \t10\ncurl\t$control\tii \t10\ninventory-end\n",
            setOf("git", "curl"), true,
        )!!
        assertTrue(parsed.isEmpty())
    }

    @Test fun missingInstalledSizeKeepsVersionWithUnknownFootprint() {
        val parsed = LinuxToolGroupCatalog.parseInventory(
            "wget\t1.21.3-1+b2\tii \t\ninventory-end\n", setOf("wget"), true,
        )!!
        assertEquals("1.21.3-1+b2", parsed["wget"]?.version)
        assertNull(parsed["wget"]?.sizeBytes)
    }

    @Test fun aptEstimateReadsAdditionalDownloadDiskAndDependencies() {
        val output = """
            Reading package lists...
            The following additional packages will be installed:
              libcurl4t64 liberror-perl
            The following NEW packages will be installed:
              curl git libcurl4t64 liberror-perl
            The following packages will be upgraded:
              libssl3t64
            1 upgraded, 4 newly installed, 0 to remove and 3 not upgraded.
            Need to get 12.5 MB/40.0 MB of archives.
            After this operation, 45.2 MB of additional disk space will be used.
            'https://user:secret@private.invalid/pool/git.deb' git 8000000 SHA256:abc
        """.trimIndent()
        val estimate = LinuxToolGroupCatalog.parseAptEstimate(output)
        assertEquals(12_500_000L, estimate.downloadBytes)
        assertEquals(45_200_000L, estimate.diskBytes)
        assertEquals(listOf("libcurl4t64", "liberror-perl", "libssl3t64"), estimate.dependencies)
        assertTrue(estimate.newPackages.contains("git"))
        assertFalse(estimate.toString().contains("private.invalid"))
    }

    @Test fun printUrisFallbackSumsExactBytesWithoutRetainingUrls() {
        val output = """
            'https://private.invalid/a.deb' git 1000000 SHA256:aa
            'https://private.invalid/b.deb' curl 2500000 SHA256:bb
        """.trimIndent()
        val estimate = LinuxToolGroupCatalog.parseAptEstimate(output)
        assertEquals(3_500_000L, estimate.downloadBytes)
        assertNull(estimate.diskBytes)
        assertFalse(LinuxToolGroupCatalog.safeDetails(output).contains("private.invalid"))
    }

    @Test fun aptEstimateIgnoresSuggestedAndMalformedSizes() {
        val output = """
            Suggested packages:
              git-doc
            Need to get https://example.invalid of archives.
            After this operation, 10 XB of additional disk space will be used.
        """.trimIndent()
        val estimate = LinuxToolGroupCatalog.parseAptEstimate(output)
        assertNull(estimate.downloadBytes)
        assertNull(estimate.diskBytes)
        assertTrue(estimate.dependencies.isEmpty())
    }

    @Test fun humanAndBinarySizesAreExactAndBounded() {
        assertEquals(500L, LinuxToolGroupCatalog.parseSizeToBytes("500 B"))
        assertEquals(1_500L, LinuxToolGroupCatalog.parseSizeToBytes("1.5 kB"))
        assertEquals(1_024L, LinuxToolGroupCatalog.parseSizeToBytes("1 KiB"))
        assertEquals(2_500_000L, LinuxToolGroupCatalog.parseSizeToBytes("2.5 MB"))
        assertEquals(1_073_741_824L, LinuxToolGroupCatalog.parseSizeToBytes("1 GiB"))
        assertNull(LinuxToolGroupCatalog.parseSizeToBytes("abc"))
        assertNull(LinuxToolGroupCatalog.parseSizeToBytes("99999999999999999999 GB"))
    }

    @Test fun aptCommandsSeparatePreviewDownloadAndUncancellableInstall() {
        val preview = LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.PREVIEW, listOf("git"))
        val download = LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.DOWNLOAD, listOf("git"))
        val install = LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.INSTALL, listOf("git"))
        for (command in listOf(preview, download, install)) {
            assertTrue(command.contains("--no-remove"))
            assertTrue(command.contains("--no-install-recommends"))
            assertTrue(command.contains("DEBIAN_FRONTEND=noninteractive"))
            assertTrue(command.contains("APT::Color=0"))
        }
        assertTrue(preview.contains("--print-uris"))
        assertTrue(preview.contains("--download-only"))
        assertFalse(download.contains("--print-uris"))
        assertTrue(download.contains("--download-only"))
        assertTrue(install.contains("--no-download"))
        try {
            LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.INSTALL, listOf("git; touch /tmp/x"))
            fail("package name injection must be rejected")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }

    @Test fun safeDetailsStripsUrlsCredentialsAndBoundsUtf8Tail() {
        val dirty = "\u001B[31mFailed\u001B[0m https://private.invalid/git.deb " +
            "Authorization: Bearer abcdef123456 api_key=supersecret sk-ABCDEFGHIJKLMNOP\n尾行完成"
        val safe = LinuxToolGroupCatalog.safeDetails(dirty, 128)
        assertFalse(safe.contains("private.invalid"))
        assertFalse(safe.contains("abcdef123456"))
        assertFalse(safe.contains("supersecret"))
        assertFalse(safe.contains("sk-ABCDEFGHIJKLMNOP"))
        assertFalse(safe.contains("\u001B"))
        assertTrue(safe.endsWith("尾行完成"))
        val bounded = LinuxToolGroupCatalog.safeDetails("line1\n" + "汉".repeat(500) + "\nlast", 64)
        assertTrue(bounded.toByteArray(Charsets.UTF_8).size <= 64)
        assertTrue(bounded.endsWith("last"))
        assertFalse(bounded.contains('\uFFFD'))
    }

    @Test fun byteSizeFormattingIsDeterministic() {
        assertEquals("—", LinuxToolGroupCatalog.formatByteSize(null))
        assertEquals("0 B", LinuxToolGroupCatalog.formatByteSize(0))
        assertEquals("999 B", LinuxToolGroupCatalog.formatByteSize(999))
        assertEquals("1.5 KB", LinuxToolGroupCatalog.formatByteSize(1_500))
        assertEquals("12.5 MB", LinuxToolGroupCatalog.formatByteSize(12_500_000))
    }
}
