// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** All transitions run on the page's UI scope. An invalidated run can never commit its result. */
internal class ToolboxRun {
    private var current: Any? = null
    private var job: Job? = null

    fun cancel() {
        current = null
        job?.cancel()
        job = null
    }

    fun <T> start(
        scope: CoroutineScope,
        work: suspend () -> T,
        failure: (Exception) -> Unit,
        success: (T) -> Unit,
    ) {
        cancel()
        val token = Any()
        current = token
        job = scope.launch {
            val result = try {
                work()
            } catch (error: Exception) {
                if (current === token) failure(error)
                return@launch
            }
            if (current === token) success(result)
        }
    }
}

internal data class TransformDraft(
    val input: String,
    val operation: TextOperation,
    val output: String? = null,
    val undo: TransformDraft? = null,
) {
    fun edit(value: String) = TransformDraft(value, operation)
    fun change(value: TextOperation) = copy(operation = value, output = null)
    fun reuse(): TransformDraft = if (output == null) this else
        TransformDraft(output, operation.inverse, undo = copy(undo = null))
}
