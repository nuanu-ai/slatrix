package ai.nuanu.slatrix.core

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test
import org.matrix.rustcomponents.sdk.MediaSource
import org.matrix.rustcomponents.sdk.NoHandle

class PhotoGroupsTest {
    private val source = object : MediaSource(NoHandle) {}

    // capability: message.photo-grid
    @Test fun `pictures form the grids every shared case says`() {
        val spec = JsonParser.parseString(File(System.getProperty("slatrix.root"), "spec/photo-groups.json").readText()).asJsonObject
        for (item in spec["cases"].asJsonArray) {
            val case = item.asJsonObject
            val unread = mutableSetOf<String>()
            val rows = case["messages"].asJsonArray.flatMapIndexed { index, value ->
                val message = value.asJsonObject
                val row = message(index, message)
                when (message["above"]?.asString) {
                    "day" -> listOf(DayDivider("day$index", row.timestamp), row)
                    "notice" -> listOf(SystemNotice("notice$index", null, row.timestamp, RoomSystemEvent(RoomSystemEvent.Kind.Joined, "@carol")), row)
                    "unread" -> listOf(row).also { unread += row.id }
                    else -> listOf(row)
                }
            }
            val grids = photoGrids(rows) { it.id in unread }.map { grid -> grid.map { it.id.toInt() } }
            assertEquals(case["name"].asString, case["grids"].asJsonArray.map { grid -> grid.asJsonArray.map { it.asInt } }, grids)
        }
    }

    private fun message(index: Int, json: JsonObject): ConversationMessage {
        fun flag(name: String) = json[name]?.asBoolean == true
        val kind = json["kind"]?.asString ?: "picture"
        val name = "photo$index.jpg"
        val attachment = when (kind) {
            "picture", "gif", "sticker" -> MessageAttachment.Kind.Image
            "video" -> MessageAttachment.Kind.Video
            "file" -> MessageAttachment.Kind.File
            else -> null
        }?.let { MessageAttachment(it, name, null, null, null, null, source, isSticker = kind == "sticker", animated = kind == "gif") }
        val messageKind = when (kind) {
            "text" -> MessageKind.Text
            "deleted" -> MessageKind.Deleted
            else -> MessageKind.Attachment
        }
        val state = when (json["state"]?.asString) {
            "sending" -> MessageSendState.Sending
            "failed" -> MessageSendState.Failed
            else -> MessageSendState.Sent
        }
        return ConversationMessage("$index", "\$$index", json["sender"].asString, json["sender"].asString,
            if (flag("caption")) "Look at this" else name, null, 1_700_000_000_000L + json["second"].asLong * 1_000, messageKind, state,
            own = false, initials = "", colorIndex = 0, attachment = attachment,
            replyTo = if (flag("reply")) ReplyPreview("\$parent", ReplyPreview.State.Ready) else null,
            reactions = List(json["reactions"]?.asInt ?: 0) { MessageReaction("👍$it", 1, false, listOf("@bob")) },
            readBy = List(json["readers"]?.asInt ?: 0) { "@reader$it" },
            thread = json["replies"]?.asInt?.let { MessageThread(it, null, null) })
    }
}
