package ai.nuanu.slatrix.core

import android.app.Application
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.ComposerDraft
import org.matrix.rustcomponents.sdk.Encryption
import org.matrix.rustcomponents.sdk.MediaFileHandle
import org.matrix.rustcomponents.sdk.MediaSource
import org.matrix.rustcomponents.sdk.MembershipState
import org.matrix.rustcomponents.sdk.NoHandle
import org.matrix.rustcomponents.sdk.NotificationSettings
import org.matrix.rustcomponents.sdk.PowerLevel
import org.matrix.rustcomponents.sdk.RawAccountDataListener
import org.matrix.rustcomponents.sdk.RecentEmoji
import org.matrix.rustcomponents.sdk.RecoveryState
import org.matrix.rustcomponents.sdk.RecoveryStateListener
import org.matrix.rustcomponents.sdk.Room
import org.matrix.rustcomponents.sdk.RoomMember
import org.matrix.rustcomponents.sdk.RoomMembersIterator
import uniffi.matrix_sdk.RoomMemberRole
import org.matrix.rustcomponents.sdk.RoomNotificationMode
import org.matrix.rustcomponents.sdk.TaskHandle
import org.matrix.rustcomponents.sdk.ThreadListEntriesListener
import org.matrix.rustcomponents.sdk.ThreadListItem
import org.matrix.rustcomponents.sdk.ThreadListService
import org.matrix.rustcomponents.sdk.Timeline
import org.matrix.rustcomponents.sdk.TimelineConfiguration
import org.matrix.rustcomponents.sdk.TimelineListener
import org.matrix.rustcomponents.sdk.UserIdentity
import org.matrix.rustcomponents.sdk.VerificationState
import org.matrix.rustcomponents.sdk.VerificationStateListener
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.atomic.AtomicBoolean

/**
 * UniFFI polls Rust futures on the caller's thread. On Android's main looper, rustls-platform-verifier's CRL check
 * throws NetworkOnMainThreadException and poisons URICertStore for 30s, causing background syncs to fail with Revoked.
 * Every SDK facade called from Main must execute SDK calls on a background dispatcher instead.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class SdkMainSafetyTest {
    private fun onMainLooper(): Boolean = Looper.myLooper() == Looper.getMainLooper()

    private fun <T> awaitWithMainLooper(done: CompletableDeferred<T>): T = runBlocking {
        withTimeout(5_000) {
            while (!done.isCompleted) {
                shadowOf(Looper.getMainLooper()).idle()
                delay(5)
            }
            done.await()
        }
    }

    private fun runOnMainAndAwait(scope: CoroutineScope, block: suspend () -> Unit) {
        val done = CompletableDeferred<Unit>()
        scope.launch {
            try {
                block()
                done.complete(Unit)
            } catch (error: Throwable) {
                done.completeExceptionally(error)
            }
        }
        awaitWithMainLooper(done)
    }

    @Test fun profileMediaAndMemberLookupsNeverCallSdkOnMainThread() {
        val sawMain = AtomicBoolean(false)
        val app = ApplicationProvider.getApplicationContext<Application>()
        val downloaded = File.createTempFile("slatrix-media-test", ".txt", app.cacheDir).apply { writeText("hi") }
        val room = object : Room(NoHandle) {
            override suspend fun member(userId: String): RoomMember {
                if (onMainLooper()) sawMain.set(true)
                return RoomMember(userId, "Alex", null, null, null, MembershipState.Join, false, PowerLevel.Value(0), false, RoomMemberRole.USER, null, false)
            }
        }
        val client = object : Client(NoHandle) {
            override suspend fun cachedAvatarUrl(): String? {
                if (onMainLooper()) sawMain.set(true)
                return null
            }
            override suspend fun avatarUrl(): String? {
                if (onMainLooper()) sawMain.set(true)
                return "mxc://example.org/me"
            }
            override suspend fun displayName(): String {
                if (onMainLooper()) sawMain.set(true)
                return "Alex"
            }
            override suspend fun getMediaContent(mediaSource: MediaSource): ByteArray {
                if (onMainLooper()) sawMain.set(true)
                return byteArrayOf(1)
            }
            override suspend fun getMediaThumbnail(mediaSource: MediaSource, width: ULong, height: ULong): ByteArray {
                if (onMainLooper()) sawMain.set(true)
                return byteArrayOf(1)
            }
            override suspend fun getMediaFile(mediaSource: MediaSource, filename: String?, mimeType: String, useCache: Boolean, tempDir: String?): MediaFileHandle {
                if (onMainLooper()) sawMain.set(true)
                return object : MediaFileHandle(NoHandle) {
                    override fun path(): String = downloaded.absolutePath
                }
            }
            override fun getRoom(roomId: String): Room = room
        }
        val source = object : MediaSource(NoHandle) {
            override fun toJson(): String = """{"url":"mxc://example.org/file"}"""
        }
        val attachment = MessageAttachment(MessageAttachment.Kind.Image, "photo.png", "image/png", 10L, 64, 64, source = source, own = true)
        val media = MatrixMedia(client, "@alex:example.org", File(app.cacheDir, "sdk-main-safety-${System.nanoTime()}"))
        val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        try {
            runOnMainAndAwait(mainScope) {
                val profile = MatrixProfile(client)
                profile.photo().first()
                profile.displayName()
                profile.current()
                media.picture(attachment, 64, 64)
                media.file(attachment)
                client.memberNames("!room:example.org", setOf("@alex:example.org"))
            }
        } finally {
            downloaded.delete()
            mainScope.cancel()
        }
        assertFalse("MatrixProfile, MatrixMedia, and Client.memberNames must run SDK calls off Main", sawMain.get())
    }

    @Test fun matrixLaterNeverCallsSdkAccountDataOnMainThread() {
        val sawMain = AtomicBoolean(false)
        val fetched = CompletableDeferred<Unit>()
        val saved = CompletableDeferred<Unit>()
        val client = object : Client(NoHandle) {
            override fun observeRawAccountDataEvent(eventType: String, listener: RawAccountDataListener): TaskHandle =
                object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            override suspend fun fetchAccountData(eventType: String): String? {
                if (onMainLooper()) sawMain.set(true)
                fetched.complete(Unit)
                return null
            }
            override suspend fun setAccountData(eventType: String, content: String) {
                if (onMainLooper()) sawMain.set(true)
                saved.complete(Unit)
            }
        }
        val app = ApplicationProvider.getApplicationContext<Application>()
        val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val later = MatrixLater(mainScope, client, SavedMessageStore(app, "@alex:example.org"), MutableStateFlow(true))
        try {
            awaitWithMainLooper(fetched)
            later.set("!room:example.org", "\$event", true)
            awaitWithMainLooper(saved)
        } finally {
            later.close()
            mainScope.cancel()
        }
        assertFalse("MatrixLater must fetch/save account data off Main", sawMain.get())
    }

    @Test fun notificationPreferencesNeverCallSdkOnMainThread() {
        val sawMain = AtomicBoolean(false)
        val settings = object : NotificationSettings(NoHandle) {
            override suspend fun getDefaultRoomNotificationMode(isEncrypted: Boolean, isOneToOne: Boolean): RoomNotificationMode {
                if (onMainLooper()) sawMain.set(true)
                return RoomNotificationMode.ALL_MESSAGES
            }
            override suspend fun setDefaultRoomNotificationMode(isEncrypted: Boolean, isOneToOne: Boolean, mode: RoomNotificationMode) {
                if (onMainLooper()) sawMain.set(true)
            }
        }
        val app = ApplicationProvider.getApplicationContext<Application>()
        val prefs = NotificationPreferences(app, "@alex:example.org")
        val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        try {
            runOnMainAndAwait(mainScope) {
                prefs.notifyAbout(settings)
                prefs.setNotifyAbout(settings, NotifyAbout.All)
            }
        } finally {
            mainScope.cancel()
        }
        assertFalse("NotificationPreferences must call SDK settings off Main", sawMain.get())
    }

    @Test fun emojiHistoryAndTypingNeverCallSdkOnMainThread() {
        val sawMain = AtomicBoolean(false)
        val fetched = CompletableDeferred<Unit>()
        val added = CompletableDeferred<Unit>()
        val typed = CompletableDeferred<Unit>()
        val room = object : Room(NoHandle) {
            override suspend fun typingNotice(isTyping: Boolean) {
                if (onMainLooper()) sawMain.set(true)
                typed.complete(Unit)
            }
        }
        val client = object : Client(NoHandle) {
            override suspend fun getRecentEmojis(): List<RecentEmoji> {
                if (onMainLooper()) sawMain.set(true)
                fetched.complete(Unit)
                return emptyList()
            }
            override suspend fun addRecentEmoji(emoji: String) {
                if (onMainLooper()) sawMain.set(true)
                added.complete(Unit)
            }
            override fun getRoom(roomId: String): Room = room
        }
        val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        try {
            val emojis = EmojiHistory(mainScope, client)
            emojis.use("🔥")
            MatrixTyping(mainScope, client, "!room:example.org").stopped()
            awaitWithMainLooper(fetched)
            awaitWithMainLooper(added)
            awaitWithMainLooper(typed)
        } finally {
            mainScope.cancel()
        }
        assertFalse("EmojiHistory and MatrixTyping must call SDK off Main", sawMain.get())
    }

    @Test fun composerConversationAndIdentityNeverCallSdkOnMainThread() {
        val sawMain = AtomicBoolean(false)
        val draftLoaded = CompletableDeferred<Unit>()
        val timelineOpened = CompletableDeferred<Unit>()
        val listenerAdded = CompletableDeferred<Unit>()
        val threadsListed = CompletableDeferred<Unit>()
        val identityChecked = CompletableDeferred<Unit>()
        val userIdentityChecked = CompletableDeferred<Unit>()
        val fakeTimeline = object : Timeline(NoHandle) {
            override suspend fun addListener(listener: TimelineListener): TaskHandle {
                if (onMainLooper()) sawMain.set(true)
                listenerAdded.complete(Unit)
                return object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            }
        }
        val fakeThreads = object : ThreadListService(NoHandle) {
            override suspend fun paginate() {
                if (onMainLooper()) sawMain.set(true)
                threadsListed.complete(Unit)
            }
            override fun items(): List<ThreadListItem> = emptyList()
            override fun subscribeToItemsUpdates(listener: ThreadListEntriesListener): TaskHandle =
                object : TaskHandle(NoHandle) { override fun cancel() = Unit }
        }
        val room = object : Room(NoHandle) {
            override fun id(): String = "!room:example.org"
            override fun ownUserId(): String = "@alex:example.org"
            override suspend fun loadComposerDraft(threadRoot: String?): ComposerDraft? {
                if (onMainLooper()) sawMain.set(true)
                draftLoaded.complete(Unit)
                return null
            }
            override suspend fun timelineWithConfiguration(configuration: TimelineConfiguration): Timeline {
                if (onMainLooper()) sawMain.set(true)
                timelineOpened.complete(Unit)
                return fakeTimeline
            }
            override fun threadListService(): ThreadListService {
                if (onMainLooper()) sawMain.set(true)
                return fakeThreads
            }
            override suspend fun membersNoSync(): RoomMembersIterator =
                object : RoomMembersIterator(NoHandle) {
                    override fun nextChunk(chunkSize: UInt) = null
                }
        }
        val fakeEncryption = object : Encryption(NoHandle) {
            override fun verificationStateListener(listener: VerificationStateListener): TaskHandle =
                object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            override fun recoveryStateListener(listener: RecoveryStateListener): TaskHandle =
                object : TaskHandle(NoHandle) { override fun cancel() = Unit }
            override suspend fun waitForE2eeInitializationTasks() {
                if (onMainLooper()) sawMain.set(true)
                identityChecked.complete(Unit)
            }
            override fun verificationState(): VerificationState = VerificationState.VERIFIED
            override fun recoveryState(): RecoveryState = RecoveryState.ENABLED
            override suspend fun userIdentity(userId: String, fallbackToServer: Boolean): UserIdentity? {
                if (onMainLooper()) sawMain.set(true)
                userIdentityChecked.complete(Unit)
                return null
            }
        }
        val client = object : Client(NoHandle) {
            override fun userId(): String = "@alex:example.org"
            override fun encryption(): Encryption = fakeEncryption
        }
        val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val composer = MatrixComposer(mainScope, room) { true }
        val conversation = MatrixConversation(mainScope, room)
        val identity = IdentityVerification(mainScope, client)
        try {
            awaitWithMainLooper(draftLoaded)
            awaitWithMainLooper(timelineOpened)
            awaitWithMainLooper(listenerAdded)
            awaitWithMainLooper(threadsListed)
            awaitWithMainLooper(identityChecked)
            awaitWithMainLooper(userIdentityChecked)
        } finally {
            identity.close()
            mainScope.cancel()
            shadowOf(Looper.getMainLooper()).idle()
        }
        assertFalse("MatrixComposer, MatrixConversation, and IdentityVerification must call SDK off Main", sawMain.get())
    }
}
