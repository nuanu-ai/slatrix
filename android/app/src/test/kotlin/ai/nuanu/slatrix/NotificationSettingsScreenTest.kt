package ai.nuanu.slatrix

import android.app.Application
import ai.nuanu.slatrix.core.AndroidTheme
import ai.nuanu.slatrix.core.NotificationPreferences
import ai.nuanu.slatrix.core.NotifyAbout
import ai.nuanu.slatrix.ui.account.LivePreferencesScreen
import ai.nuanu.slatrix.ui.account.LiveNotificationSettings
import ai.nuanu.slatrix.ui.account.NotificationRows
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isSelected
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertEquals
import org.matrix.rustcomponents.sdk.ClientException
import org.matrix.rustcomponents.sdk.NoHandle
import org.matrix.rustcomponents.sdk.NotificationSettings
import org.matrix.rustcomponents.sdk.RoomNotificationMode
import kotlinx.coroutines.runBlocking
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(application = Application::class, sdk = [35], qualifiers = "w412dp-h892dp-420dpi")
class NotificationSettingsScreenTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    // capability: notifications.defaults
    // capability: notifications.previews
    @Test fun preferencesChooseWhatNotifiesAndWhetherAlertsShowMessageText() {
        val notifyAbout = mutableStateOf<NotifyAbout?>(NotifyAbout.All)
        val previews = mutableStateOf(true)
        compose.setContent {
            SlatrixTheme {
                LivePreferencesScreen(false, null, AndroidTheme.Neutral, {}, {}, {}) {
                    NotificationRows(notifyAbout.value, previews.value, null, { notifyAbout.value = it }, { previews.value = it })
                }
            }
        }
        compose.onNodeWithText("All new messages").assertExists()
        compose.onNodeWithText("Notify me about").performClick()
        compose.onNode(hasText("All new messages") and isSelected()).assertExists()
        compose.onNodeWithText("Nothing").performClick()
        compose.runOnIdle { assertEquals(NotifyAbout.None, notifyAbout.value) }
        compose.onNodeWithText("Notify me about").performClick()
        compose.onNodeWithText("Direct messages, mentions & keywords").performClick()
        compose.runOnIdle { assertEquals(NotifyAbout.DirectAndMentions, notifyAbout.value) }

        compose.onNodeWithText("Show message previews").assertIsOn().performClick()
        compose.runOnIdle { assertEquals(false, previews.value) }
    }

    @Test fun everyPreferenceTitleAndHeadingStartsAtOneInset() {
        compose.setContent {
            SlatrixTheme { LivePreferencesScreen(false, null, AndroidTheme.Neutral, {}, {}, {}) { NotificationRows(NotifyAbout.All, true, null, {}, {}) } }
        }
        val starts = listOf("Notifications", "Notify me about", "Show message previews", "Appearance", "Color mode",
            "Colored", "Chat wallpaper", "Increase contrast", "Message text size")
            .associateWith { compose.onNodeWithText(it, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot.left }
        assertEquals(starts.toString(), 1, starts.values.distinct().size)
    }

    @Test fun aChoiceTheServerRefusesGoesBackAndSaysSo() {
        val rules = object : NotificationSettings(NoHandle) {
            override suspend fun getDefaultRoomNotificationMode(isEncrypted: Boolean, isOneToOne: Boolean) = RoomNotificationMode.ALL_MESSAGES
            override suspend fun setDefaultRoomNotificationMode(isEncrypted: Boolean, isOneToOne: Boolean, mode: RoomNotificationMode) =
                throw ClientException.Generic("offline", null)
        }
        compose.setContent { SlatrixTheme { LiveNotificationSettings("@alex:example.org") { rules } } }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("All new messages").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Notify me about").performClick()
        compose.onNodeWithText("Direct messages, mentions & keywords").performClick()
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Couldn't save. Try again.").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Notify me about").performClick()
        compose.waitUntil(5_000) {
            compose.onAllNodes(hasText("All new messages") and isSelected()).fetchSemanticsNodes().isNotEmpty()
        }
    }

    @Test fun settingsThatCannotLoadSaySo() {
        compose.setContent { SlatrixTheme { LiveNotificationSettings("@alex:example.org") { throw ClientException.Generic("offline", null) } } }
        compose.waitUntil(5_000) { compose.onAllNodesWithText("Couldn't load your settings.").fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun aPhoneSetToNothingShowsItWithoutTheServer() {
        runBlocking { NotificationPreferences(compose.activity, "@alex:example.org").setNotifyAbout(object : NotificationSettings(NoHandle) {}, NotifyAbout.None) }
        compose.setContent { SlatrixTheme { LiveNotificationSettings("@alex:example.org") { throw ClientException.Generic("offline", null) } } }
        compose.onNodeWithText("Nothing").assertExists()
    }
}
