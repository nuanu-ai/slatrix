package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.MessageReaction
import ai.nuanu.slatrix.core.MessageSendState
import ai.nuanu.slatrix.ui.account.PhotoActions
import ai.nuanu.slatrix.ui.account.PhotoGrid
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import android.app.Application
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.MediaSource
import org.matrix.rustcomponents.sdk.NoHandle
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class PhotoGridTest {
    @get:Rule val compose = createComposeRule()
    private val photos = mutableStateOf(emptyList<ConversationMessage>())
    private val opened = mutableListOf<String>()
    private val pressed = mutableListOf<String>()
    private val loads = mutableListOf<String>()
    private val placed = mutableSetOf<String>()

    private fun photo(index: Int) = ConversationMessage("$index", "\$$index", "@mira:example.org", "Mira", "photo$index.jpg", null,
        1_700_000_000_000L + index, MessageKind.Attachment, MessageSendState.Sent, false, "M", 0,
        attachment = MessageAttachment(MessageAttachment.Kind.Image, "photo$index.jpg", "image/jpeg", 1_024, 800, 600, object : MediaSource(NoHandle) {
            override fun toJson() = "photo$index"
        }))

    private fun show(count: Int) {
        photos.value = List(count, ::photo)
        compose.setContent {
            SlatrixTheme {
                PhotoGrid(photos.value, MaterialTheme.shapes.large, { picture, _, _, _ -> loads += picture.name; null },
                    PhotoActions({ message, _ -> opened += message.id }, { pressed += it.id },
                        onPlaced = { message, place -> if (place == null) placed -= message.id else placed += message.id }))
            }
        }
    }

    private fun cell(index: Int) = compose.onNodeWithContentDescription("Photo ${index + 1} of", substring = true)
    private fun place(index: Int) = cell(index).fetchSemanticsNode().boundsInRoot

    // capability: message.photo-grid
    @Test fun aTapOpensThatPictureAndALongPressActsOnItAlone() {
        show(4)
        cell(2).performClick()
        cell(1).performTouchInput { longClick() }
        assertEquals(listOf("2") to listOf("1"), opened to pressed)
    }

    // capability: message.photo-grid
    @Test fun picturesInPlaceStayPutWhileAnAlbumArrivesAndPeopleReact() {
        show(2)
        val first = place(0) to place(1)
        for (count in 3..7) {
            compose.runOnIdle { photos.value = List(count, ::photo) }
            assertEquals("With $count pictures", first, place(0) to place(1))
            if (count > 3) assertEquals("With $count pictures the grid is no taller", place(2).height, place(0).height, 1f)
        }
        val fifth = place(4)
        compose.runOnIdle {
            photos.value = photos.value.map { if (it.id == "1") it.copy(reactions = listOf(MessageReaction("🎉", 2, true, listOf("@sam:example.org")))) else it }
        }
        compose.onNodeWithContentDescription("🎉 2").assertExists()
        assertEquals(Triple(first.first, first.second, fifth), Triple(place(0), place(1), place(4)))
    }

    // capability: message.photo-grid
    @Test fun aPictureLoadsOnceHoweverManyFollowIt() {
        show(1)
        for (count in 2..7) compose.runOnIdle { photos.value = List(count, ::photo) }
        compose.waitForIdle()
        assertEquals(List(5) { "photo$it.jpg" }, loads)
    }

    // capability: message.photo-grid
    @Test fun aPictureThatIsGoneHasNoPlace() {
        show(7)
        compose.waitForIdle()
        assertEquals(List(7) { "$it" }.toSet(), placed)
        compose.runOnIdle { photos.value = photos.value.filter { it.id !in setOf("1", "5") } }
        compose.waitForIdle()
        assertEquals("From its own tile or behind the last", setOf("0", "2", "3", "4", "6"), placed)
        compose.runOnIdle { photos.value = emptyList() }
        compose.waitForIdle()
        assertEquals(emptySet<String>(), placed)
    }

    // capability: message.photo-grid
    @Test fun theLastPictureShownSaysHowManyMoreThereAre() {
        show(7)
        compose.runOnIdle {
            photos.value = photos.value.map { it.copy(reactions = listOf(MessageReaction("🎉", 2, true, listOf("@sam:example.org")))) }
        }
        compose.onNode(hasContentDescription("Photo 5 of 7, 2 more")).assertExists()
        compose.onNodeWithText("+2", useUnmergedTree = true).assertExists()
        compose.onAllNodesWithContentDescription("🎉 2").assertCountEquals(4)
        compose.onNodeWithContentDescription("🎉 6").assertExists()
        cell(5).assertDoesNotExist()
    }
}
