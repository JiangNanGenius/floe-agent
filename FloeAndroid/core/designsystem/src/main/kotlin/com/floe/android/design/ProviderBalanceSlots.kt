package com.floe.android.design

import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf

/** Rendering only. Feature modules never receive credentials or network operations. */
class ProviderBalanceSlots(
    val summary: @Composable (String) -> String?,
    val entry: @Composable (String?) -> Unit,
)
val LocalProviderBalances = staticCompositionLocalOf<ProviderBalanceSlots?> { null }
