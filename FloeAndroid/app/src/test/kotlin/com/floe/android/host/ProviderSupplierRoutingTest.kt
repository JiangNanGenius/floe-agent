// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host

import com.floe.android.feature.providers.CatalogFilterUi
import com.floe.android.feature.providers.ProviderFormLogic
import com.floe.android.feature.providers.ProviderServiceRoleUi
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProviderSupplierRoutingTest {
    @Test fun distinctGeminiConnectionsStaySeparate() {
        val entries = ProviderWire.decodeCatalogRows(Json.parseToJsonElement("""
            {"rows":[
              {"presetID":"google","name":"Images","kind":"googleGemini",
               "baseURL":"https://generativelanguage.googleapis.com/v1","authStyle":"apiKeyHeader",
               "serviceOffers":[{"role":"conversation","authStyle":"bearer","models":["chat"]},
                 {"role":"image","models":["photo"]},{"role":"video","models":["movie"]}]},
              {"presetID":"google-gemini-chat","name":"Gemini","kind":"custom","authStyle":"bearer",
               "baseURL":"https://generativelanguage.googleapis.com/v1beta/openai"}]}
        """))!!
        val (media, chat) = entries
        val conversation = ProviderServiceRoleUi.CONVERSATION
        val image = ProviderServiceRoleUi.IMAGE
        val video = ProviderServiceRoleUi.VIDEO
        assertEquals(setOf(image, video), media.servedRoles.toSet())
        assertFalse(conversation in media.serviceOfferModels)
        assertFalse(ProviderFormLogic.canPrefill(media, conversation))
        assertTrue(ProviderFormLogic.canPrefill(media, image))
        assertTrue(ProviderFormLogic.canPrefill(media, video))
        assertTrue(ProviderFormLogic.canPrefill(chat, conversation))
        assertFalse(ProviderFormLogic.canPrefill(chat, image))
        assertFalse(ProviderFormLogic.canPrefill(chat, video))
        assertEquals(listOf(media), ProviderFormLogic.matchingOfficial(entries, "PHOTO", CatalogFilterUi.ALL))
    }

    @Test fun primaryHostWinsWithoutRewritingLegacyEndpoint() {
        val entries = ProviderWire.decodeCatalogRows(Json.parseToJsonElement("""
            {"rows":[
              {"presetID":"a","name":"A","baseURL":"https://a.invalid/v1","isConfigured":true,
               "domains":["b.invalid","old.invalid"]},
              {"presetID":"b","name":"B","baseURL":"https://b.invalid/v1"}]}
        """))!!
        fun search(query: String) = ProviderFormLogic.matchingOfficial(entries, query, CatalogFilterUi.ALL)
        assertEquals("b", search(" B.INVALID ").first().catalogEntryId)
        assertEquals("https://a.invalid/v1", search("old.invalid").single().endpointAbsoluteString)
        assertEquals(entries, search(""))
    }

    @Test fun onlyChatSuggestionsAreFilteredAndDeduplicated() {
        val payload = Json.parseToJsonElement("""
            {"discoveredModels":[{"id":"video","capabilities":0},{"id":"legacy","future":true},
                {"id":"dual","capabilities":0},{"id":"dual","capabilities":5},
                {"id":"dual","capabilities":1},{"id":"text","capabilities":[1,4]}]}
        """)
        assertEquals(6, ProviderWire.decodeDiscoveredModels(payload).size)
        assertEquals(listOf("legacy","dual","text"),
            ProviderWire.conversationSuggestions(payload).map { it.remoteModelID })
    }
}
