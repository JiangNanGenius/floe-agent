// SPDX-License-Identifier: MPL-2.0
package com.floe.android.feature.providers

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProviderVideoOfferTest {
    private val video = ProviderServiceRoleUi.VIDEO
    private val id = "volcengine-agent-plan"
    private val endpoint = "https://ark.cn-beijing.volces.com/api/plan/v3"
    private val choice = SupplierChoice(id, "Test", id, endpoint, "", "bearer", false, false)
    private val draft = ProviderDraftSnapshot(role = video, supplier = choice, baseUrl = endpoint)
    private val remote = "doubao-seedance-2.5-flash"
    private val row = requireNotNull(
        ProviderFormLogic.stageManualModel(emptyList(), remote, "Existing", "one", video),
    ).single()
    private val offer = OfficialMediaModelUi("Flash", remote, row, id, endpoint)

    @Test
    fun suggestionsRequireEndpointPresetAndRole() {
        assertTrue(ProviderFormLogic.matchesVideoOffer(draft, offer))
        assertTrue(ProviderFormLogic.matchesVideoOffer(draft.copy(baseUrl = "$endpoint/"), offer))
        assertFalse(ProviderFormLogic.matchesVideoOffer(draft.copy(supplier = null), offer))
        assertFalse(ProviderFormLogic.matchesVideoOffer(draft.copy(supplier = choice.copy(presetId = "volcengine")), offer))
        assertFalse(ProviderFormLogic.matchesVideoOffer(draft.copy(role = ProviderServiceRoleUi.IMAGE), offer))
        assertFalse(ProviderFormLogic.matchesVideoOffer(draft, offer.copy(presetId = "alibaba-token-plan")))
    }

    @Test
    fun changedAddressRejectsLateOffer() {
        for (url in listOf("", "https://example.invalid/api/plan/v3", "https://ark.cn-beijing.volces.com/api/v3",
            "$endpoint?x", "$endpoint#x", "$endpoint//", endpoint.replace(".com/", ".com:444/"),
            endpoint.replace("plan", "%70lan"), endpoint.replace("https:", "http:"))) {
            assertFalse(ProviderFormLogic.matchesVideoOffer(draft.copy(baseUrl = url), offer))
        }
    }

    @Test
    fun explicitSelectionKeepsExistingRowAndDoesNotEnableIt() {
        val saved = row.copy(enabled = false, selectedForSave = false)
        val result = ProviderFormLogic.stageOfficialMediaModel(
            listOf(saved), offer, { error("duplicate") }, video,
        )
        assertEquals(listOf(saved.copy(selectedForSave = true)), result)
    }
}
