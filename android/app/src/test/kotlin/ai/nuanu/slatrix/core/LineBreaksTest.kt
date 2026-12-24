package ai.nuanu.slatrix.core

import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LineBreaksTest {
    // capability: message.rich-text
    @Test fun `short words and dashes keep their neighbours as every shared case says`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/line-breaks.json").readText()).asJsonObject
        for (case in spec["cases"].asJsonArray.map { it.asJsonObject }) {
            val text = case["text"].asString
            assertEquals(case["name"].asString, text, text.replace('~', ' ').withTiedWords(20).replace('\u00A0', '~'))
        }
    }

    @Test fun `words with no room to share a line stay free`() {
        val text = "на проектирование готово — смотрите"
        assertEquals("на\u00A0проектирование готово\u00A0— смотрите", text.withTiedWords(17))
        assertEquals("on a narrower line", "на проектирование готово\u00A0— смотрите", text.withTiedWords(16))
        assertEquals("on one where nothing fits", text, text.withTiedWords(7))
        val name = "от Анна\u00A0Смирнова"
        assertEquals("a name already held together counts whole", name, name.withTiedWords(15))
    }

    // The longest text a message can show, with nowhere to break.
    @Test fun `one endless word takes no time`() {
        val started = System.nanoTime()
        "ф".repeat(65_536).withTiedWords(20)
        val millis = (System.nanoTime() - started) / 1_000_000
        assertTrue("$millis ms", millis < 200)
    }
}
