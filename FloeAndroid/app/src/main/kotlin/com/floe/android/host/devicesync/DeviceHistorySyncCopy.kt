// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

/**
 * Bilingual product copy for paired-device address recovery.
 *
 * Kept in Kotlin because this lane owns only Kotlin sources; strings stay
 * concise and avoid internal transport or port identifiers in ordinary UI.
 */
internal data class DeviceHistorySyncCopy(
    val refreshPeerAddress: String,
    val refreshPeerAddressTitle: String,
    val refreshPeerAddressHint: String,
    val pasteLatestPairing: String,
    val updateAndConnect: String,
    val updateAddressOnly: String,
    val peerAddressUpdated: String,
    val peerAddressUnchanged: String,
    val peerIdentityMismatch: String,
    val peerAddressMissing: String,
    val relayRequired: String,
    val transferRecoveryHint: String,
    val peerFingerprint: String,
) {
    companion object {
        fun forLanguage(languageTag: String?): DeviceHistorySyncCopy =
            if (languageTag.orEmpty().startsWith("zh", ignoreCase = true)) Chinese else English

        val English = DeviceHistorySyncCopy(
            refreshPeerAddress = "Refresh connection address",
            refreshPeerAddressTitle = "Refresh device address",
            refreshPeerAddressHint = "If this device restarted or changed networks, copy its latest pairing info from its Device Sync settings and paste it here. Its fingerprint must match, and existing sharing permissions are kept.",
            pasteLatestPairing = "Paste the latest pairing info",
            updateAndConnect = "Update and find conversations",
            updateAddressOnly = "Update address only",
            peerAddressUpdated = "Connection address updated. Sharing permissions are unchanged.",
            peerAddressUnchanged = "The pairing address hasn’t changed. Try finding shared conversations to reconnect.",
            peerIdentityMismatch = "This pairing info belongs to a different device fingerprint. The saved device was not changed.",
            peerAddressMissing = "This pairing info has no usable local network or relay address.",
            relayRequired = "The other device only provided a relay address that isn’t configured here. Refresh its pairing info on the same local network, or configure the same relay.",
            transferRecoveryHint = "If the other device restarted or changed networks, refresh its connection address below, or try finding shared conversations again.",
            peerFingerprint = "Device fingerprint",
        )

        val Chinese = DeviceHistorySyncCopy(
            refreshPeerAddress = "刷新连接地址",
            refreshPeerAddressTitle = "刷新设备地址",
            refreshPeerAddressHint = "若对方设备已重启或更换网络，请在对方的“设备同步”设置中复制最新配对信息并粘贴到此处。需核对设备指纹一致，原有共享权限会保留。",
            pasteLatestPairing = "粘贴最新配对信息",
            updateAndConnect = "更新并查找会话",
            updateAddressOnly = "仅更新地址",
            peerAddressUpdated = "已更新对方连接地址，共享权限保持不变。",
            peerAddressUnchanged = "配对地址没有变化，可再次查找已共享的会话以重新连接。",
            peerIdentityMismatch = "该配对信息的设备指纹不一致，未修改已保存的设备。",
            peerAddressMissing = "该配对信息中没有可用的局域网或中继地址。",
            relayRequired = "对方仅提供了本机未配置的中继地址。请在同一局域网下刷新对方配对信息，或配置相同的中继。",
            transferRecoveryHint = "若对方设备已重启或更换网络，可在下方刷新其连接地址，或再次尝试查找已共享的会话。",
            peerFingerprint = "设备指纹",
        )
    }
}
