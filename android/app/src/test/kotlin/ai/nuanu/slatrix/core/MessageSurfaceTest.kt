package ai.nuanu.slatrix.core

import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

class MessageSurfaceTest {
    // capability: conversation.sheets
    @Test fun `a long text is one every shared case says is`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/message-sheets.json").readText()).asJsonObject
        for (case in spec["cases"].asJsonArray.map { it.asJsonObject }) {
            val runs = MessageBodyRenderer.render(case["body"].asString, case["html"].takeUnless { it.isJsonNull }?.asString)
            assertEquals(case["name"].asString, case["long"].asBoolean, MessageSurface.isLong(runs))
        }
    }
}
