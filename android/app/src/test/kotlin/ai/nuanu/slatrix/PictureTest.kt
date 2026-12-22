package ai.nuanu.slatrix

import ai.nuanu.slatrix.core.MessageAttachment
import ai.nuanu.slatrix.ui.account.LocalPictures
import ai.nuanu.slatrix.ui.account.PictureKey
import ai.nuanu.slatrix.ui.account.PictureLoadState
import ai.nuanu.slatrix.ui.account.SessionPictures
import ai.nuanu.slatrix.ui.account.picture
import ai.nuanu.slatrix.ui.account.pictureState
import android.app.Application
import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.MediaSource
import org.matrix.rustcomponents.sdk.NoHandle
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35])
class PictureTest {
    @get:Rule val compose = createComposeRule()
    private class Source(private val revision: String) : MediaSource(NoHandle) {
        override fun url() = "mxc://example.org/private"
        override fun toJson() = "{\"url\":\"${url()}\",\"key\":\"$revision\"}"
    }
    private val attachment = MessageAttachment(MessageAttachment.Kind.Image, "photo.png", "image/png", 1024, 16, 16, Source("first"))
    private fun png() = ByteArrayOutputStream().also { out ->
        Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG, 100, out)
    }.toByteArray()
    private fun displayed() = compose.onAllNodesWithContentDescription("Private picture").fetchSemanticsNodes().size

    // capability: message.image
    @Test fun aDifferentSessionLoadsItsOwnImageForTheSameMediaUrl() {
        val session = mutableStateOf(SessionPictures())
        val first = session.value
        val requested = CompletableDeferred<Unit>()
        compose.setContent {
            CompositionLocalProvider(LocalPictures provides session.value) {
                val owner = session.value
                picture(attachment, 16, 16, false) { _, _, _, _ ->
                    if (owner === first) png() else { requested.complete(Unit); null }
                }?.let { Image(it, "Private picture") }
            }
        }
        compose.waitUntil { displayed() == 1 }
        compose.runOnIdle { session.value = SessionPictures() }
        compose.waitForIdle()
        compose.waitUntil { requested.isCompleted }
        assertEquals("Denied in the new session, so the old decoded image must disappear", 0, displayed())
    }

    // capability: message.image
    @Test fun aNewEncryptionKeyCannotReuseTheOldDecryption() = changedSource(false)

    // capability: message.image
    @Test fun aNewThumbnailCannotReuseTheOldPreview() = changedSource(true)

    // capability: message.image
    @Test fun aStillPictureInAFormatThatCanMoveIsKeptForItsReturn() {
        val shown = mutableStateOf(true)
        var first: PictureLoadState? = null
        val webp = attachment.copy(name = "photo.webp", mimeType = "image/webp")
        compose.setContent {
            CompositionLocalProvider(LocalPictures provides remember { SessionPictures() }) {
                if (shown.value) {
                    val state = pictureState(webp, 16, 16, false, allowAnimation = true) { _, _, _, _ -> png() }
                    SideEffect { if (first == null) first = state }
                    state.bitmap?.let { Image(it, "Private picture") }
                }
            }
        }
        compose.waitUntil { displayed() == 1 }
        compose.runOnIdle { shown.value = false }
        compose.waitForIdle()
        first = null
        compose.runOnIdle { shown.value = true }
        compose.waitForIdle()
        assertTrue("There at its first frame, with nothing to load", first?.bitmap != null && first?.settled == true)
    }

    // capability: message.image
    @Test fun aPictureStaysWhenItsTileChangesSizeAndTheNewSizeDoesNotLoad() {
        val size = mutableIntStateOf(16)
        val moved = mutableStateOf(false)
        val bare = mutableListOf<Int>()
        compose.setContent {
            CompositionLocalProvider(LocalPictures provides remember { SessionPictures() }) {
                key(moved.value) {
                    val image = picture(attachment, size.intValue, size.intValue, false) { _, width, _, _ -> if (width == 16) png() else error("offline") }
                    SideEffect { if (size.intValue != 16 && image == null) bare += size.intValue }
                    image?.let { Image(it, "Private picture") }
                }
            }
        }
        compose.waitUntil { displayed() == 1 }
        compose.runOnIdle { size.intValue = 32 }
        compose.waitForIdle()
        assertEquals("Still shown once the new size failed", 1, displayed())
        compose.runOnIdle { size.intValue = 48; moved.value = true }
        compose.waitForIdle()
        assertEquals("Also in a tile of its own", 1, displayed())
        assertEquals("Without a frame between", emptyList<Int>(), bare)
    }

    // capability: message.image
    @Test fun aMovingPictureStopsOnceAnimationsAreOffThoughItsStillDoesNotLoad() {
        val gif = java.util.Base64.getDecoder().decode("R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7")
        val moves = mutableStateOf(true)
        var state = PictureLoadState()
        compose.setContent {
            CompositionLocalProvider(LocalPictures provides remember { SessionPictures() }) {
                state = pictureState(attachment.copy(name = "wave.gif", mimeType = "image/gif"), 16, 16, false, moves.value) { _, _, _, _ ->
                    if (moves.value) gif else error("offline")
                }
            }
        }
        compose.waitUntil { state.settled }
        assertTrue("It moves to begin with", state.animated != null)
        compose.runOnIdle { moves.value = false }
        compose.waitUntil { state.settled && !moves.value }
        compose.waitForIdle()
        assertEquals(null, state.animated)
    }

    // capability: message.image
    @Test fun aPictureSeenAgainStandsInOnceItsOtherSizeIsDropped() {
        val pictures = SessionPictures()
        fun size(side: Int) = PictureKey("photo" to null, side, side, full = false, playable = false)
        val small = ImageBitmap(16, 16)
        pictures.keep(size(16), small)
        pictures.keep(size(32), ImageBitmap(32, 32))
        pictures.kept(size(16))
        pictures.trimToSize(16 * 16 * 4)
        assertSame(small, pictures.standIn("photo" to null))
    }

    private fun changedSource(thumbnail: Boolean) {
        val current = mutableStateOf(if (thumbnail) attachment.copy(thumbnail = Source("first")) else attachment)
        val first = current.value
        val requested = CompletableDeferred<Unit>()
        var staleFrame = false
        compose.setContent {
            val item = current.value
            val image = picture(item, 16, 16, false) { _, _, _, _ ->
                if (item === first) png() else { requested.complete(Unit); null }
            }
            SideEffect { if (item !== first && image != null) staleFrame = true }
            image?.let { Image(it, "Private picture") }
        }
        compose.waitUntil { displayed() == 1 }
        compose.runOnIdle {
            current.value = if (thumbnail) first.copy(thumbnail = Source("second")) else first.copy(source = Source("second"))
        }
        compose.waitForIdle()
        compose.waitUntil { requested.isCompleted }
        assertEquals(0, displayed())
        assertFalse("A changed source never composes the old pixels, even before the new loader runs", staleFrame)
    }
}
