package ai.nuanu.slatrix.core

import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

class LineBreaksTest {
    // capability: message.rich-text
    @Test fun `short words and dashes keep their neighbours as every shared case says`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/line-breaks.json").readText()).asJsonObject
        for (case in spec["cases"].asJsonArray.map { it.asJsonObject }) {
            val text = case["text"].asString
            assertEquals(case["name"].asString, text, text.replace('~', ' ').withTiedWords().replace('\u00A0', '~'))
        }
    }

    @Test fun `a word too long for a narrow bubble starts a line of its own`() {
        val text = "и достопримечательностями"
        assertEquals(text, text.withTiedWords())
    }
}
