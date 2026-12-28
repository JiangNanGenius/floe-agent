// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceProject
import java.util.UUID

/** Ephemeral captions from one paired computer's entire live directory. No reverse lookup. */
internal class DeviceProjectCodes(directory: List<DeviceProject>) {
    private val codes: Map<DeviceProject, String?>

    init {
        val ids = directory.map { it.projectID }
        require(ids.distinct().size == ids.size) // DeviceV2Session rejects duplicate IDs on the wire.
        val grants = directory.mapTo(hashSetOf()) { it.grantID }
        val prefixes = intArrayOf(8, 13, 18)
        val names = ids.associateWith { it.toString().uppercase() }
        val counts = prefixes.map { width -> names.values.groupingBy { it.take(width) }.eachCount() }
        codes = directory.associateWith { item ->
            val id = item.projectID
            if (id == UUID(0, 0) || id in grants) return@associateWith null
            val canonical = names.getValue(id)
            prefixes.indices.firstNotNullOfOrNull { i ->
                canonical.take(prefixes[i]).takeIf { counts[i][it] == 1 }
            }
        }
    }

    fun code(project: DeviceProject): String? = codes[project]
}
