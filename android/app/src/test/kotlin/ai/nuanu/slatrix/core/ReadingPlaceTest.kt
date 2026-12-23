package ai.nuanu.slatrix.core

import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

class ReadingPlaceTest {
    private val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/reading-place.json").readText()).asJsonObject

    private fun each(section: String, check: (String, JsonObject) -> Unit) =
        spec[section].asJsonArray.map { it.asJsonObject }.forEach { check(it["name"].asString, it) }
    private val JsonElement?.id get() = this?.takeUnless { it.isJsonNull }?.asString
    private val JsonElement.ids get() = asJsonArray.map { it.asString }
    private val JsonObject.messages get() = (this["messages"] as JsonArray).filterNot { it.asString.startsWith("unsent:") }
        .map { ReadingPlace.Entry(it.asString.substringAfter(':'), ':' !in it.asString) }

    @Test fun `what a conversation opens with as seen matches every shared case`() = each("opens") { name, case ->
        assertEquals(name, case["seen"].id, ReadingPlace.opened(case.messages, case["line"].id))
    }

    @Test fun `what the screen shows moves the mark as every shared case has it`() = each("shows") { name, case ->
        assertEquals(name, case["now"].id, ReadingPlace.showed(case.messages, case["seen"].id, case["onScreen"].ids.toSet()))
    }

    // capability: conversation.new-below
    @Test fun `the count of messages below matches every shared case`() = each("count") { name, case ->
        val around = case["around"]?.asBoolean == true
        assertEquals(name, case["count"].takeUnless { it.isJsonNull }?.asInt ?: 0, ReadingPlace.below(case.messages, case["seen"].id, around))
    }

    // capability: conversation.back-from-quote
    @Test fun `the way back after a quote matches every shared case`() = each("back") { name, case ->
        val back = case["steps"].asJsonArray.map { it.asJsonObject }.fold(emptyList<String>()) { back, step ->
            when {
                step.has("follow") -> WayBack.followed(back, step["follow"].asString)
                step.has("use") -> WayBack.used(back)
                step.has("open") -> emptyList()
                else -> WayBack.showed(back, step["show"].ids.toSet(), step["newest"]?.asBoolean == true)
            }
        }
        assertEquals(name, case["back"].id, back.lastOrNull())
    }
}
