package ai.nuanu.slatrix.core

import android.app.Application
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Runs on Robolectric for Android's own Unicode tables. */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class LargeEmojiTest {
    // capability: message.large-emoji
    @Test fun `a message of only emoji shows them large as every shared case says`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/large-emoji.json").readText()).asJsonObject
        for (case in spec["cases"].asJsonArray.map { it.asJsonObject }) {
            val runs = MessageBodyRenderer.render(case["body"].asString, case["html"].takeUnless { it.isJsonNull }?.asString)
            assertEquals(case["name"].asString, case["large"].asBoolean, MessageBodyRenderer.isLargeEmoji(runs))
        }
    }
}
