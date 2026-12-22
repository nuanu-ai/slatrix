package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ChannelActionFailure
import ai.nuanu.slatrix.core.ConnectionState

import ai.nuanu.slatrix.core.waiting
import ai.nuanu.slatrix.core.SavedPreview
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.mutableStateMapOf
import android.content.ActivityNotFoundException
import ai.nuanu.slatrix.BuildConfig
import ai.nuanu.slatrix.core.AccountState
import ai.nuanu.slatrix.core.AttachmentImport
import ai.nuanu.slatrix.core.ComposerTarget
import ai.nuanu.slatrix.core.AndroidTheme
import ai.nuanu.slatrix.core.AppearancePreferences
import ai.nuanu.slatrix.core.MatrixAccount
import ai.nuanu.slatrix.core.MatrixMedia
import java.io.File
import ai.nuanu.slatrix.core.MatrixChannel
import ai.nuanu.slatrix.core.MatrixForward
import ai.nuanu.slatrix.core.MatrixLinks
import org.matrix.rustcomponents.sdk.MessageType
import ai.nuanu.slatrix.core.MatrixLater
import ai.nuanu.slatrix.core.MatrixSaved
import ai.nuanu.slatrix.core.SavedMessage
import ai.nuanu.slatrix.core.SavedMessageStore
import ai.nuanu.slatrix.core.MatrixConversation
import org.matrix.rustcomponents.sdk.Client
import ai.nuanu.slatrix.core.ConversationView
import ai.nuanu.slatrix.core.IdentityState
import ai.nuanu.slatrix.core.IdentityVerification
import ai.nuanu.slatrix.core.MatrixAvatars
import ai.nuanu.slatrix.core.MatrixRooms
import ai.nuanu.slatrix.core.MatrixSearch
import ai.nuanu.slatrix.core.MatrixPeople
import ai.nuanu.slatrix.core.MatrixProfile
import ai.nuanu.slatrix.core.PeopleSearchState
import ai.nuanu.slatrix.core.Person
import ai.nuanu.slatrix.core.MessageSearchState
import ai.nuanu.slatrix.core.RecentSearchStore
import ai.nuanu.slatrix.core.RoomListState
import ai.nuanu.slatrix.core.MatrixWorkspace
import ai.nuanu.slatrix.core.ConversationState
import ai.nuanu.slatrix.core.ComposerState
import ai.nuanu.slatrix.core.WorkspacePreferences
import ai.nuanu.slatrix.core.WorkspaceRail
import ai.nuanu.slatrix.core.WrittenThreads
import ai.nuanu.slatrix.push.NotificationTarget
import ai.nuanu.slatrix.push.LaterReminders
import ai.nuanu.slatrix.push.NotificationText
import ai.nuanu.slatrix.push.PushNotifications
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import androidx.activity.compose.BackHandler
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Snackbar
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import kotlinx.coroutines.CancellationException
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.rememberCoroutineScope
import ai.nuanu.slatrix.core.OpenChannel
import ai.nuanu.slatrix.core.ActivityKind
import ai.nuanu.slatrix.core.ConversationMessage
import ai.nuanu.slatrix.core.MatrixActivity
import ai.nuanu.slatrix.core.ActivityBadge
import ai.nuanu.slatrix.core.MessageKind
import ai.nuanu.slatrix.core.RoomUnread
import ai.nuanu.slatrix.core.inWorkspace
import ai.nuanu.slatrix.core.readWith
import ai.nuanu.slatrix.core.MatrixThreadFeed
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.ThreadFeedState
import ai.nuanu.slatrix.core.ThreadUnreadPolicy
import ai.nuanu.slatrix.core.WorkspaceMembership
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.ui.platform.LocalContext
import androidx.core.net.toUri
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
fun SlatrixApp(account: MatrixAccount, identity: IdentityVerification?, rooms: MatrixRooms?, workspace: MatrixWorkspace?,
    notification: NotificationTarget? = null, threads: MatrixWorkspace? = null, activity: MatrixActivity? = null,
    search: MatrixSearch? = null, people: MatrixPeople? = null, onNotificationHandled: (NotificationTarget) -> Unit = {}) {
    val state by account.state.collectAsState()
    SlatrixApp(state, account::selectHomeserver, account::signIn, account::signInWithBrowser, account::restore,
        account::signOut, account::cancel, identity, rooms, workspace, notification, threads, activity, search, people, onNotificationHandled, account::signInAgain)
}

@Composable
internal fun SlatrixApp(
    state: AccountState,
    onSelectHomeserver: (String) -> Unit,
    onSignIn: (String, String) -> Unit,
    onSignInWithBrowser: () -> Unit,
    onRestore: () -> Unit,
    onSignOut: () -> Unit,
    onCancel: () -> Unit,
    identity: IdentityVerification?,
    rooms: MatrixRooms?,
    workspace: MatrixWorkspace?,
    notification: NotificationTarget? = null,
    threads: MatrixWorkspace? = null,
    activity: MatrixActivity? = null,
    search: MatrixSearch? = null,
    people: MatrixPeople? = null,
    onNotificationHandled: (NotificationTarget) -> Unit = {},
    /** False when the server can't be reached. */
    onSignInAgain: suspend () -> Boolean = { true },
) {
    RequestNotificationPermission(signedIn = state is AccountState.Connected, configured = BuildConfig.PUSH_GATEWAY.isNotEmpty())
    val context = LocalContext.current
    val appearance = remember(context) { AppearancePreferences(context) }
    var darkOverride by rememberSaveable { mutableStateOf(appearance.darkMode) }
    val dark = darkOverride ?: isSystemInDarkTheme()
    var theme by rememberSaveable { mutableStateOf(appearance.theme) }
    var chatWallpaper by rememberSaveable { mutableStateOf(appearance.chatWallpaper) }
    var increaseContrast by rememberSaveable { mutableStateOf(appearance.increaseContrast) }
    var messageScale by rememberSaveable { mutableFloatStateOf(appearance.messageScale) }
    var server by rememberSaveable { mutableStateOf("") }
    var you by rememberSaveable { mutableStateOf(false) }
    var preferences by rememberSaveable { mutableStateOf(false) }
    // An invitation opened from Home, pushed over it.
    var invitation by rememberSaveable { mutableStateOf<String?>(null) }
    // Someone's profile, pushed over whatever is open, and the name to show until theirs loads.
    var person by rememberSaveable { mutableStateOf<Pair<String, String?>?>(null) }
    var editingProfile by rememberSaveable { mutableStateOf(false) }
    var newMessage by rememberSaveable { mutableStateOf(false) }
    // Browse channels or Create a channel, pushed over Home; null while neither is open.
    var channels by rememberSaveable { mutableStateOf<ChannelPage?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    // Back during a restore leaves the app; cancelling would show sign-in with the session still saved.
    BackHandler(enabled = (state as? AccountState.Connecting)?.restoring == false || state is AccountState.ChooseMethod ||
        state is AccountState.BrowserSignIn || (state as? AccountState.Failed)?.let { it.options != null && !it.canRetryRestore } == true) {
        onCancel()
    }
    var restoreFailed by remember { mutableStateOf(false) }
    LaunchedEffect(state) { if ((state as? AccountState.Failed)?.canRetryRestore == true) restoreFailed = true }
    val failure = state as? AccountState.Failed
    val connecting = state as? AccountState.Connecting
    val options = when (val current = state) {
        is AccountState.ChooseMethod -> current.options
        is AccountState.Connecting -> current.options
        is AccountState.Failed -> current.options
        else -> null
    }
    if (state is AccountState.Connected) {
        key(state.client) {
                val userId = state.userId
                val client = state.client
                var workspaceThemes by remember(appearance, userId) { mutableStateOf(appearance.workspaceThemes(userId)) }
                val media = remember(client) { MatrixMedia(client, userId, File(context.cacheDir, "media")) }
                val workspacePreferences = remember(userId, context) { WorkspacePreferences(context, userId) }
                val laterScope = rememberCoroutineScope()
                // Later's cards and place outlive its tab, so coming back to it neither reads nor scrolls again.
                val laterPreviews = remember(userId) { mutableStateMapOf<Pair<String, String>, SavedPreview?>() }
                val laterList = rememberLazyListState()
                // Later is the account's list, shared with the Mac through account data; Home's card, the message sheet
                // and the Later page read it here. Once sync is back it reads the account again and writes what waited.
                val laterSync = remember(client, userId, rooms) {
                    MatrixLater(laterScope, client, SavedMessageStore(context, userId),
                        rooms?.connection?.map { it == ConnectionState.Connected } ?: flowOf(false))
                }
                DisposableEffect(laterSync) { onDispose { laterSync.close() } }
                val later = laterSync.list.collectAsState().value
                val saved = later.saved
                val setSaved: (String, String, Boolean) -> Unit = { roomId, eventId, save -> laterSync.set(roomId, eventId, save) }
                // Each reminder still to come waits in WorkManager, so it notifies even with the app closed.
                LaunchedEffect(later, userId) {
                    LaterReminders(context).sync(userId, later) { item ->
                        val room = rooms?.state?.value?.rooms?.firstOrNull { it.id == item.roomId }
                        val preview = rooms?.client?.let { MatrixSaved(it).preview(item) }
                        if (preview == null) (room?.name ?: "Slatrix") to "Reminder"
                        else NotificationText.message(room?.name.orEmpty(), preview.senderName, room?.direct == true, preview.body)
                            .let { (title, text) -> title to "Reminder: $text" }
                    }
                }
                var remembered by rememberSaveable(userId) { mutableStateOf(workspacePreferences.selectedSpaceId) }
                val identityState = identity?.state?.collectAsState()?.value ?: IdentityState()
                val selected = workspace?.selected?.collectAsState()?.value
                val pictures = remember(client) { SessionPictures() }
                val avatars = remember(client) { SessionAvatars(MatrixAvatars(client)::thumbnail) }
                val userAvatarUrl by remember(client) { MatrixProfile(client).photo() }.collectAsState(null)
                // Kept across visits and asked again on each, so You opens on your name rather than swapping it in.
                val ownName by produceState<String?>(null, client, you) {
                    value = try { MatrixProfile(client).displayName() } catch (cancelled: CancellationException) { throw cancelled }
                        catch (_: Exception) { value }
                }
                // Read inside derivedStateOf, so room list updates recompose the app only when the workspace changes.
                // Only a pick is saved: a fallback while spaces still load must not replace what the person chose.
                val roomList = rooms?.state?.collectAsState()
                val showing = rememberUpdatedState(selected?.room)
                val selectedSpaceId by remember(roomList, userId) {
                    derivedStateOf {
                        val list = roomList?.value
                        if (list?.spacesKnown == true) WorkspaceRail.choose(remembered, showing.value, list.spaces, list.rooms)
                        else remembered?.takeUnless { it == WorkspaceRail.AllToken }
                    }
                }
                val chooseSpace: (String?) -> Unit = { id ->
                    (id ?: WorkspaceRail.AllToken).let { remembered = it; workspacePreferences.selectedSpaceId = it }
                }
                // Warm the top visible Home rooms while idle so the first tap after a cold restart opens on frame 0.
                LaunchedEffect(workspace, rooms, selectedSpaceId, selected == null) {
                    if (selected != null) return@LaunchedEffect
                    val targetWorkspace = workspace ?: return@LaunchedEffect
                    val source = rooms ?: return@LaunchedEffect
                    source.state.collect { list ->
                        if (list.rooms.isEmpty()) return@collect
                        val visible = list.rooms.filter { WorkspaceMembership.includes(it.direct, it.spaceIds, selectedSpaceId) }
                        val collapsed = workspacePreferences.collapsedSections
                        fun shownIn(section: String, items: List<RoomSummary>) =
                            if (section !in collapsed) items else items.filter { it.unread != ai.nuanu.slatrix.core.UnreadBadge.None }
                        val priority = (shownIn("Starred", visible.filter { it.starred }) +
                            shownIn("Channels", visible.filter { !it.starred && !it.direct }) +
                            shownIn("Direct", visible.filter { !it.starred && it.direct })).map { it.id }
                        targetWorkspace.warm(priority)
                    }
                }
                val thread = threads?.selected?.collectAsState()?.value
                // A thread's root follows the channel under it, which alone sees the root's edits.
                LaunchedEffect(thread?.conversation, selected?.conversation) {
                    val channel = selected?.conversation?.takeIf { selected.room.id == thread?.room?.id } ?: return@LaunchedEffect
                    thread?.conversation?.followRoot(channel.state)
                }
                // Opens a message highlighted in its conversation and a thread reply in its thread too: for notifications
                // and Activity, and next for search results and reply quotes.
                var openedActivityItemId by remember(userId) { mutableStateOf<String?>(null) }
                val jump: (RoomSummary, String, String?) -> Unit = remember(workspace, threads) {
                    { room, eventId, threadRoot ->
                        workspace?.jumpTo(room, eventId, threadRoot)
                        if (threadRoot != null) threads?.open(room, threadRoot, at = eventId) else threads?.back()
                    }
                }
                // The Threads filter's feed lives here, under the covers, so coming back from a thread finds it as it was.
                var threadRooms by remember(userId) { mutableStateOf<List<RoomSummary>?>(null) }
                var threadFeed by remember(userId) { mutableStateOf(ThreadFeedState()) }
                var activeThreadFeed by remember(userId) { mutableStateOf<MatrixThreadFeed?>(null) }
                LaunchedEffect(rooms, threadRooms) {
                    val client = rooms?.client ?: return@LaunchedEffect
                    val list = threadRooms ?: return@LaunchedEffect
                    val feed = MatrixThreadFeed(this, client, userId, list, written = workspace?.written ?: WrittenThreads())
                    activeThreadFeed = feed
                    try {
                        feed.state.collect { threadFeed = it }
                    } finally {
                        if (activeThreadFeed === feed) activeThreadFeed = null
                    }
                }
                // Cross-device reads clear stale message alerts (without erasing newer pushes) and keep Activity read.
                LaunchedEffect(rooms, activity) {
                    val source = rooms ?: return@LaunchedEffect
                    launch {
                        source.connection.collect {
                            if (it == ConnectionState.Connected) PushNotifications(context).clearDeleted(source.client)
                        }
                    }
                    launch {
                        val act = activity ?: return@launch
                        source.connection.collect { conn ->
                            if (conn == ConnectionState.Connected) {
                                val known = source.state.first { !it.loading }.rooms
                                if (known.isNotEmpty()) act.backfillFromServer(source.client, known)
                            }
                        }
                    }
                    launch {
                        source.readRooms.collect { read ->
                            PushNotifications(context).clearRead(read)
                            activity?.markRoomMessagesRead(read.roomId, throughTimestamp = read.throughTimestamp)
                            activity?.let { act -> launch { act.reconcileReceipts(source.client, setOf(read.roomId)) } }
                        }
                    }
                    launch {
                        var previous: Map<String, RoomSummary>? = null
                        source.state.collect { roomState ->
                            val current = roomState.rooms.associateBy { it.id }
                            val act = activity
                            if (act != null && previous != null) {
                                val changed = HashSet<String>()
                                for ((id, summary) in current) {
                                    val before = previous?.get(id) ?: continue
                                    // A deletion shows here when it was the newest message or an unread one.
                                    if (before.latest != summary.latest || before.unread != summary.unread) {
                                        launch { PushNotifications(context).clearDeleted(source.client, id) }
                                    }
                                    if (before.mentions > 0 && summary.mentions == 0L) {
                                        act.markRoomMentionsRead(id, throughTimestamp = summary.latest?.timestamp)
                                    }
                                    val readRelevantChanged = before.unread != summary.unread ||
                                        before.mentions != summary.mentions ||
                                        before.resumeAt != summary.resumeAt ||
                                        before.latest != summary.latest
                                    if (readRelevantChanged && act.items.value.any { it.unread && it.roomId == id }) {
                                        changed += id
                                    }
                                }
                                if (changed.isNotEmpty()) launch { act.reconcileReceipts(source.client, changed) }
                            }
                            previous = current
                        }
                    }
                }
                LaunchedEffect(rooms, activeThreadFeed) {
                    val feed = activeThreadFeed ?: return@LaunchedEffect
                    val source = rooms ?: return@LaunchedEffect
                    var previous: Map<String, RoomSummary>? = null
                    source.state.collect { roomState ->
                        val current = roomState.rooms.associateBy { it.id }
                        previous?.let { before ->
                            for ((id, summary) in current) {
                                if (before[id] != summary) feed.refresh(id)
                            }
                        }
                        previous = current
                    }
                }
                LaunchedEffect(notification, userId, rooms, workspace, threads) {
                    val target = notification ?: return@LaunchedEffect
                    if (target.userId != userId) {
                        onNotificationHandled(target)
                    } else if (workspace != null && rooms != null) {
                        val room = rooms.state.mapNotNull { target.roomFor(userId, it.rooms) }.first()
                        openNotification(target, room, workspace, threads) {
                            you = false
                            preferences = false
                            invitation = null
                            channels = null
                            person = null
                            editingProfile = false
                            newMessage = false
                        }
                        onNotificationHandled(target)
                    }
                }
                val activeTheme = AppearancePreferences.resolveTheme(selectedSpaceId, theme, workspaceThemes)
                SlatrixTheme(dark = dark, theme = activeTheme, chatWallpaper = chatWallpaper, increaseContrast = increaseContrast, messageScale = messageScale) {
                CompositionLocalProvider(LocalAvatarLoader provides avatars, LocalPictures provides pictures) { Box(Modifier.fillMaxSize()) {
                    val signInAgain: () -> Unit = {
                        laterScope.launch {
                            if (!onSignInAgain()) notice = "Couldn’t connect to this server. Try again."
                        }
                    }
                    ProvideConnection(rooms?.connection, rooms?.let { it::retry }, signInAgain.takeIf { state.expiry != null }) { ConnectedAccountScreen(identityState,
                        { identity?.requestVerification() }, { identity?.acceptVerification() },
                        { identity?.confirmMatch() }, { identity?.rejectMismatch() }, { identity?.recover(it) },
                        { identity?.cancel() }, { identity?.retry() }) {
                        // Bottom to top: each page is pushed over the ones before it in this order.
                        LiveWorkspace(listOfNotNull(
                            selected?.let { WorkspaceCover(it.room.id) {
                                LiveConversation(it, workspace, workspace, jump, rooms, media, saved, setSaved, people, { id, name -> person = id to name },
                                    activity = activity, openedActivityItemId = openedActivityItemId) { root, row, openedWith, replying ->
                                    threads?.open(it.room, root, root = row, openedWith = openedWith, replying = replying)
                                }
                            } },
                            thread?.let { WorkspaceCover("${it.room.id} ${it.threadRoot}") {
                                LiveConversation(it, threads, workspace, jump, rooms, media, saved, setSaved, people, { id, name -> person = id to name },
                                    activity = activity, openedActivityItemId = openedActivityItemId,
                                    onThreadRead = { roomId, rootId, eventId, through ->
                                        activeThreadFeed?.markThreadRead(roomId, rootId, eventId)
                                        selected?.takeIf { ch -> ch.room.id == roomId && ch.threadRoot == null }
                                            ?.conversation?.markLocalThreadRead(rootId, eventId, through)
                                    })
                            } },
                            WorkspaceCover("you") {
                                LiveYouScreen(userId, ownName,
                                    { preferences = true }, onSignOut, onViewProfile = { name -> person = userId to name },
                                    onBack = { you = false }, avatarUrl = userAvatarUrl)
                            }.takeIf { you },
                            channels?.let { page -> WorkspaceCover("channels") {
                                val openChannel: (RoomSummary) -> Unit = { room -> channels = null; threads?.back(); workspace?.open(room) }
                                if (page == ChannelPage.Browse) LiveBrowseChannels(rooms, selectedSpaceId, openChannel) { channels = null }
                                else LiveCreateChannel(rooms, selectedSpaceId, roomList?.value?.spaces?.firstOrNull { it.id == selectedSpaceId }?.name,
                                    openChannel, { notice = it }) { channels = null }
                            } },
                            person?.let { (id, name) -> WorkspaceCover("person $id") {
                                LivePersonProfile(id, name, userId, people, rooms?.state, { room ->
                                    person = null
                                    you = false
                                    threads?.back()
                                    // Message from the conversation already open just goes back to it, where you were.
                                    if (selected?.room?.id != room.id) workspace?.open(room)
                                }, onEdit = { editingProfile = true }, knownAvatarUrl = userAvatarUrl.takeIf { id == userId }) { person = null }
                            } },
                            WorkspaceCover("new message") {
                                LiveNewMessage(userId, people, rooms, { room -> newMessage = false; threads?.back(); workspace?.open(room) }) { newMessage = false }
                            }.takeIf { newMessage },
                            WorkspaceCover("edit profile") {
                                LiveEditProfile(client, userId, people?.known(userId)?.takeIf { it.name != it.id }) { editingProfile = false }
                            }.takeIf { editingProfile },
                            invitation?.let { id -> WorkspaceCover("invitation") {
                                LiveInvitation(id, rooms, { room -> invitation = null; threads?.back(); workspace?.open(room) },
                                    { space -> invitation = null; chooseSpace(space) }, { notice = it }) { invitation = null }
                            } },
                            WorkspaceCover("preferences") {
                                val activeSpaceName = selectedSpaceId?.let { id -> roomList?.value?.spaces?.firstOrNull { it.id == id }?.name }
                                LivePreferencesScreen(
                                    dark = dark,
                                    darkOverride = darkOverride,
                                    theme = theme,
                                    onColorMode = { appearance.darkMode = it; darkOverride = it },
                                    onTheme = { appearance.theme = it; theme = it },
                                    onBack = { preferences = false },
                                    chatWallpaper = chatWallpaper,
                                    onChatWallpaper = { appearance.chatWallpaper = it; chatWallpaper = it },
                                    increaseContrast = increaseContrast,
                                    onIncreaseContrast = { appearance.increaseContrast = it; increaseContrast = it },
                                    activeWorkspaceId = selectedSpaceId,
                                    activeWorkspaceName = activeSpaceName,
                                    workspaceTheme = selectedSpaceId?.let { workspaceThemes[it] },
                                    onWorkspaceTheme = { id, chosen ->
                                        appearance.setWorkspaceTheme(id, chosen, userId)
                                        workspaceThemes = appearance.workspaceThemes(userId)
                                    },
                                    messageScale = messageScale,
                                    onMessageScale = { messageScale = it; appearance.messageScale = it },
                                ) {
                                    LiveNotificationSettings(userId) { client.getNotificationSettings() }
                                }
                            }.takeIf { preferences },
                        )) {
                            LiveHome(userId, userAvatarUrl, rooms, workspace, search, people, activity, jump, { you = true }, selectedSpaceId, chooseSpace,
                                { channels = it }, { invitation = it }, { newMessage = true }, { id, name -> person = id to name },
                                onSnapshotRoomThreads = { id ->
                                    activeThreadFeed?.snapshotRoomThreads(id) to
                                        selected?.takeIf { ch -> ch.room.id == id && ch.threadRoot == null }?.conversation?.snapshotThreads()
                                },
                                onRoomMarkedRead = { id, snapshots ->
                                    activeThreadFeed?.markRoomRead(id, snapshots?.first)
                                    selected?.takeIf { ch -> ch.room.id == id && ch.threadRoot == null }
                                        ?.conversation?.markAllLocalThreadsRead(snapshots?.second)
                                }, later = { open ->
                                    LaterScreen(later, roomList?.value?.rooms.orEmpty(), { item -> rooms?.client?.let { MatrixSaved(it).preview(item) } },
                                        LaterActions({ item -> roomList?.value?.rooms?.firstOrNull { it.id == item.roomId }?.let { room ->
                                            open(room, item.eventId)
                                        } }, { item, state -> laterSync.set(item.roomId, item.eventId, state) },
                                            { item, at -> laterSync.remind(item.roomId, item.eventId, at) },
                                            { item -> setSaved(item.roomId, item.eventId, false) }), laterPreviews, laterList)
                                }) {
                                LiveActivity(activity, rooms, threads, selectedSpaceId, threadFeed,
                                    onOpenActivityItem = { item, room ->
                                        openedActivityItemId = item.id
                                        jump(room, item.eventId, item.threadRoot)
                                    },
                                    openRoomId = selected?.takeIf { it.threadRoot == null }?.room?.id,
                                    openConversation = selected?.takeIf { it.threadRoot == null }?.conversation,
                                    onInvitation = { invitation = it },
                                    onOpenRoom = { room -> threads?.back(); workspace?.open(room) },
                                    onThreadsShown = { activeThreadFeed?.refresh() },
                                    onMarkAllThreadsRead = {
                                        laterScope.launch {
                                            val marked = activeThreadFeed?.markAllRead().orEmpty()
                                            for (item in marked) {
                                                PushNotifications(context).clearMessages(item.roomId, throughTimestamp = item.timestamp, threadRoot = item.rootId)
                                                activity?.markThreadRead(item.roomId, item.rootId, throughTimestamp = item.timestamp)
                                                selected?.takeIf { ch -> ch.room.id == item.roomId && ch.threadRoot == null }
                                                    ?.conversation?.markLocalThreadRead(item.rootId, item.eventId, item.timestamp)
                                            }
                                        }
                                    }) { list ->
                                    if (list.map { it.id }.toSet() != threadRooms?.map { it.id }?.toSet()) threadRooms = list
                                }
                            }
                        }
                    } }
                    notice?.let { LaunchedEffect(it) { delay(UiMetrics.NoticeMillis); notice = null } }
                    // One place for both, so a notice never sits on top of the account's warning.
                    (notice ?: state.warning)?.let { text ->
                        Snackbar(Modifier.align(Alignment.BottomCenter).padding(UiMetrics.GapLarge)) { Text(text) }
                    }
                } }
                }
        }
    } else {
        SlatrixTheme(dark = dark, theme = theme, chatWallpaper = chatWallpaper, increaseContrast = increaseContrast, messageScale = messageScale) {
            when {
                state is AccountState.BrowserSignIn -> {
                    val browser = state
                    var error by remember(browser.attemptId) { mutableStateOf<String?>(null) }
                    val open = {
                        try {
                            CustomTabsIntent.Builder().build().launchUrl(context, browser.url.toUri())
                            error = null
                        } catch (_: ActivityNotFoundException) { error = "Install a browser to continue." }
                    }
                    LaunchedEffect(browser.attemptId) { open() }
                    BrowserSignInScreen(browser.options.homeserver, error, open, onCancel)
                }
                // Like Slack's launch, a first restore shows only the background.
                connecting?.restoring == true && !restoreFailed -> Box(Modifier.fillMaxSize().background(SlatrixTheme.colors.canvas))
                connecting?.restoring == true || failure?.canRetryRestore == true ->
                    RestoreSessionScreen(connecting != null, failure?.message, onRestore, onSignOut)
                options != null && (options.password || options.oauth || options.sso) ->
                    SignInMethodsScreen(options, connecting != null, failure?.message, onSignIn, onSignInWithBrowser, onCancel)
                else -> AccountProviderScreen(server, { server = it }, connecting != null, failure?.message,
                    { onSelectHomeserver(server) }, onCancel)
            }
        }
    }
}

/** A channel, or with [OpenChannel.threadRoot] a thread, collected here so its updates recompose only this. */
@Composable
internal fun LiveConversation(open: OpenChannel, owner: MatrixWorkspace?, main: MatrixWorkspace?,
    jump: (RoomSummary, String, String?) -> Unit, rooms: MatrixRooms?, media: MatrixMedia, saved: List<SavedMessage>,
    onSetSaved: (String, String, Boolean) -> Unit, people: MatrixPeople?, onPerson: (userId: String, name: String?) -> Unit,
    activity: MatrixActivity? = null,
    openedActivityItemId: String? = null,
    onThreadRead: (roomId: String, rootId: String, eventId: String, throughTimestamp: Long) -> Unit = { _, _, _, _ -> },
    /** Opens a thread, with the reply count the opener showed, which only the replies bar does, to read it or to reply. */
    onOpenThread: (root: String, row: ConversationMessage?, openedWith: Int?, replying: Boolean) -> Unit = { _, _, _, _ -> }) {
    val context = LocalContext.current
    // The message and the copy read when Forward was tapped, so the copy is the message the page shows.
    var forwarding by remember { mutableStateOf<Pair<ConversationMessage, MessageType>?>(null) }
    // The room as the list follows it, so a change of name, topic or permissions shows while it's open; read only
    // below, so other rooms' updates don't recompose the conversation.
    val roomList = rooms?.state?.collectAsState()
    val room by remember(open.room, roomList) {
        derivedStateOf { roomList?.value?.rooms?.firstOrNull { it.id == open.room.id } ?: open.room }
    }
    val conversation = open.conversation
    val composer = open.composer
    LaunchedEffect(conversation, rooms) { rooms?.refusedChanges?.collect { conversation?.refused(it) } }
    val timeline = conversation?.state?.collectAsState()?.value ?: open.waiting()
    // Tombstone deleted messages observed in the open timeline so in-flight Activity backfill cannot resurrect them.
    val deletedEventIds = remember(timeline.rows) {
        timeline.rows.mapNotNullTo(HashSet()) { row ->
            (row as? ConversationMessage)?.takeIf { it.kind == MessageKind.Deleted }?.eventId
        }
    }
    LaunchedEffect(activity, open.room.id, deletedEventIds) {
        if (deletedEventIds.isNotEmpty()) activity?.remove(open.room.id, deletedEventIds)
    }
    val draft = composer?.state?.collectAsState()?.value ?: ComposerState()
    val scope = rememberCoroutineScope()
    var looking by remember { mutableStateOf<kotlinx.coroutines.Job?>(null) }
    // A quote, a link and a pin don't know their message's thread, so it is looked up before jumping. The reader's last
    // word wins, whichever lookup or load is slower.
    val stay = { looking?.cancel(); conversation?.stay() }
    val follow = { target: RoomSummary, id: String ->
        stay()
        looking = scope.launch { jump(target, id, main?.threadRootOf(target.id, id)) }
    }
    var details by rememberSaveable(open.room.id) { mutableStateOf(false) }
    // A direct message's header opens the other person once its room info names exactly one, as Slack's does.
    val counterpart by produceState<Person?>(null, open.room.id, people) {
        if (open.room.direct) value = people?.counterpart(open.room.id)
    }
    // Every row takes these callbacks, so they stay the same as the timeline changes, or each change redraws every message.
    val shown by rememberUpdatedState(timeline)
    val openPerson by rememberUpdatedState(onPerson)
    val profile = remember { { id: String -> openPerson(id, shown.rows.firstNotNullOfOrNull { (it as? ConversationMessage)?.takeIf { row -> row.senderId == id }?.senderName }) } }
    var notice by remember { mutableStateOf<String?>(null) }
    notice?.let { LaunchedEffect(it) { delay(UiMetrics.NoticeMillis); notice = null } }
    val actions = remember(rooms, open.room.id, conversation) {
        rooms?.client?.let { client ->
            val channel = MatrixChannel(client, open.room.id)
            ChannelDetailsActions(channel::members, channel::save, channel::leave, channel::invite, channel::notifications,
                channel::setNotifications, pins = {
                val pins = rememberConversation(client, open.room.id, ConversationView.Pins)
                // Unpins through the conversation, which outlives the page, so going back doesn't cancel it.
                PinnedMessages(
                    pins?.state?.collectAsState()?.value ?: ConversationState(loading = false, error = "Couldn’t load pins"),
                    loadPicture = { attachment, width, height, full -> media.picture(attachment, width, height, full) },
                ) {
                    conversation?.pin(it, false)
                }
            }, files = {
                val files = rememberConversation(client, open.room.id, ConversationView.Files)
                val state = files?.state?.collectAsState()?.value ?: ConversationState(loading = false, error = "Couldn’t load files")
                // Asks for the next page, which after a failed one is that page again.
                SharedFiles(state, { attachment, width, height, full -> media.picture(attachment, width, height, full) },
                    { openAttachment(context, media, it) }, { media.file(it) }) { files?.loadOlder() }
            })
        }
    }
    Box(Modifier.fillMaxSize()) {
        // Details push over the conversation, which stays under them as it was.
        Covered(forwarding != null) { LiveWorkspace(listOfNotNull(actions?.takeIf { details }?.let { actions -> WorkspaceCover("details") {
            val spaces by remember(roomList) { derivedStateOf { roomList?.value?.spaces.orEmpty() } }
            ChannelDetailsScreen(room, timeline.ownUserId, actions, onLeft = { details = false; owner?.back() }, onOpenMessage = { id ->
                details = false
                follow(open.room, id)
            }, spaces, onPerson = profile) { details = false }
        } })) {
        // A Matrix link in a message opens here.
        ProvideMatrixLinks({ roomList?.value?.rooms.orEmpty() }, { alias -> rooms?.client?.let { MatrixLinks.roomIdOf(it, alias) } },
            { target, event ->
                if (event != null) follow(target, event)
                else { if (open.threadRoot != null) owner?.back(); main?.open(target) }
            }, profile, { notice = it }) {
        fun row(root: String) = shown.rows.firstOrNull { (it as? ConversationMessage)?.eventId == root } as? ConversationMessage
        LaunchedEffect(room.direct, conversation) { conversation?.setDirect(room.direct) }
        LaunchedEffect(room.unread, room.latest, room.resumeAt, conversation, open.threadRoot) {
            if (open.threadRoot == null) conversation?.refreshThreadUnread()
        }
        val messageActions = rememberMessageActions(conversation, composer, main, room)
        val clearRead = { event: String, through: Long ->
            PushNotifications(context).clearMessages(open.room.id, threadRoot = open.threadRoot, throughTimestamp = through)
            if (open.threadRoot != null) {
                activity?.markThreadRead(open.room.id, open.threadRoot, throughTimestamp = through)
                onThreadRead(open.room.id, open.threadRoot, event, through)
            } else activity?.markRoomMessagesRead(open.room.id, throughTimestamp = through)
        }
        LiveChannelScreen(room, timeline, draft, { composer?.edit(it); if (draft.target !is ComposerTarget.Edit) open.typing?.changed(it) }, { if (draft.target !is ComposerTarget.Edit) stay(); composer?.send(); open.typing?.stopped() },
            { owner?.back() }, { conversation?.loadOlder() },
            { event -> owner?.read(open, event) { through -> clearRead(event, through) } },
            { if (draft.error != null) composer?.retry() else if (conversation?.retry() != true) owner?.retry(open) },
            { conversation?.retrySend(it) }, { conversation?.deleteUnsent(it) },
            { root -> onOpenThread(root, row(root), null, false) },
            open.threadRoot, messageActions.let { actions ->
                val savedHere = remember(saved, open.room.id) { saved.filter { it.roomId == open.room.id }.map { it.eventId }.toSet() }
                remember(actions, savedHere, open.threadRoot) {
                    // Marking a channel unread leaves it, as in Slack, so it shows unread in the list; a thread has its own read state.
                    val markUnread = fun() { scope.launch { if (conversation?.markUnread() == true) owner?.back() } }
                    actions.copy(saved = savedHere, onSave = { message, save ->
                        message.eventId?.let { onSetSaved(open.room.id, it, save) }
                    }, onForward = { m ->
                        scope.launch { conversation?.forwardable(m)?.let { forwarding = m to it } ?: run { notice = "This message can’t be forwarded." } }
                    }, onMarkUnread = markUnread.takeIf { open.threadRoot == null })
                }
            },
            ComposerActions(onCancelTarget = { composer?.cancelTarget() }, people = composer?.people?.collectAsState()?.value,
                onNeedPeople = { composer?.loadPeople() },
                onMention = { start, end, candidate -> composer?.mention(start, end, candidate) },
                onFormat = { start, end, kind, href -> composer?.format(start, end, kind, href) }, onAlsoToChannel = { composer?.alsoToChannel(it) },
                onAttach = { uris -> stay(); conversation?.sendAttachments(uris.map { uri -> { AttachmentImport(context).prepare(uri) } }) },
                recentEmoji = messageActions.recent, onUseEmoji = { main?.emojiHistory?.use(it) }), { conversation?.loadNewer(it) },
            onShowNewest = { stay(); conversation?.showNewest() },
            { eventId -> follow(open.room, eventId) },
            { attachment, width, height, full -> media.picture(attachment, width, height, full) },
            { openAttachment(context, media, it) }, { media.file(it) }, { counterpart?.let { onPerson(it.id, it.name) } ?: run { details = true } },
            typing = open.typing?.others?.collectAsState(emptyList())?.value.orEmpty(), onPerson = profile,
            loadThreadOrigin = { conversation?.threadOrigin(it) }, onSendShown = { conversation?.sendShown() },
            onOpenReplies = { root, replies -> onOpenThread(root, row(root), replies, false) }, replying = open.replying,
            // Slack opens the thread ready to type after Reply in thread.
            onReplyInThread = { root -> onOpenThread(root, row(root), null, true) },
            onWatching = { watching ->
                val here = open.room.id to open.threadRoot
                if (watching) PushNotifications.watched = here
                // A thread over its channel may already have taken over.
                else if (PushNotifications.watched == here) PushNotifications.watched = null
            },
            onLanded = { conversation?.landed() },
            onHighlightSeen = { seenRow ->
                val eventId = seenRow.eventId
                if (eventId != null) {
                    scope.launch {
                        // Snapshot eligible unread items BEFORE awaiting receipt delivery so later edits stay unread.
                        val matching = activity?.items?.value.orEmpty().filter {
                            it.unread && it.roomId == open.room.id && it.eventId == eventId &&
                                (it.receiptEventId == null || it.id == openedActivityItemId)
                        }
                        val tappedEdit = matching.firstOrNull { it.id == openedActivityItemId && it.receiptEventId != null }
                        if (tappedEdit != null && matching.size == 1) {
                            activity?.markRead(tappedEdit.id)
                        } else {
                            val acked = conversation?.acknowledgeSeen(eventId, seenRow.timestamp) == true
                            if (acked) {
                                activity?.markReadIds(matching.mapTo(HashSet()) { it.id })
                                clearRead(eventId, seenRow.timestamp)
                            } else if (matching.isNotEmpty() && matching.all { it.kind == ActivityKind.Reaction }) {
                                activity?.markReadIds(matching.mapTo(HashSet()) { it.id })
                            }
                        }
                    }
                }
            })
        }
        } }
        forwarding?.let { (message, content) ->
            ForwardScreen(message, room, roomList?.value?.rooms.orEmpty().filter { it.canPost }, { destination, note ->
                val fresh = conversation?.forwardable(message)
                    ?: return@ForwardScreen "This message can’t be forwarded."
                if (fresh != content) {
                    val latest = timeline.rows.firstOrNull { (it as? ConversationMessage)?.eventId == message.eventId }
                        as? ConversationMessage ?: message
                    forwarding = latest to fresh
                    return@ForwardScreen "The message changed. Check it, then forward."
                }
                rooms?.client?.let { MatrixForward(it).forward(fresh, open.room.id, destination.id, note) }
                    ?: "Couldn’t forward this message."
            }, { destination ->
                forwarding = null
                notice = if (destination.direct) "Forwarded to ${destination.name}." else "Forwarded to #${destination.name}."
            }) { forwarding = null }
        }
        notice?.let { Snackbar(Modifier.align(Alignment.BottomCenter).padding(UiMetrics.GapLarge)) { Text(it) } }
    }
}

/** The room in [view], open while its caller shows: leaving cancels the scope, which closes it. */
@Composable
private fun rememberConversation(client: Client, roomId: String, view: ConversationView): MatrixConversation? {
    val scope = rememberCoroutineScope()
    return remember { runCatching { client.getRoom(roomId) }.getOrNull()?.let { MatrixConversation(scope, it, view = view) } }
}

/** Collects the room list here, so its updates recompose Home rather than the whole app. */
@Composable
internal fun LiveHome(userId: String, userAvatarUrl: String?, rooms: MatrixRooms?, workspace: MatrixWorkspace?, search: MatrixSearch?,
    people: MatrixPeople?, feed: MatrixActivity?,
    jump: (RoomSummary, String, String?) -> Unit, onYou: () -> Unit,
    selectedSpaceId: String?, onSpace: (String?) -> Unit, onChannels: (ChannelPage) -> Unit, onInvitation: (String) -> Unit, onNewMessage: () -> Unit,
    onPerson: (userId: String, name: String?) -> Unit,
    onSnapshotRoomThreads: (String) -> Pair<Map<String, String>?, Map<String, Pair<String?, Long>>?>,
    onRoomMarkedRead: (String, Pair<Map<String, String>?, Map<String, Pair<String?, Long>>?>?) -> Unit,
    /** Later's page, given how to open one of its messages. */
    later: @Composable (open: (RoomSummary, String) -> Unit) -> Unit,
    activity: @Composable () -> Unit) {
    val state = rooms?.state?.collectAsState()?.value ?: RoomListState()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var pendingJump by remember(workspace) { mutableStateOf<kotlinx.coroutines.Job?>(null) }
    val open: (String) -> Unit = remember(rooms, workspace) {
        { id ->
            rooms?.state?.value?.rooms?.firstOrNull { it.id == id }?.let { workspace?.open(it) }
        }
    }
    // A hit and a saved message don't know their thread, so it is looked up first: a reply opens in its thread.
    val follow = { room: RoomSummary, id: String ->
        pendingJump?.cancel()
        pendingJump = scope.launch { jump(room, id, workspace?.threadRootOf(room.id, id)) }
    }
    // Whatever else the reader opens meanwhile is where they go.
    LaunchedEffect(workspace) {
        workspace?.selected?.map { it?.room?.id to it?.at }?.distinctUntilChanged()?.collect { pendingJump?.cancel() }
    }
    val preferences = remember(userId, context) { WorkspacePreferences(context, userId) }
    var collapsed by remember(preferences) { mutableStateOf(preferences.collapsedSections) }
    // Read only by the tab bar, so a new Activity item doesn't recompose Home.
    val activityItems = feed?.items?.collectAsState()
    // Home lists rooms only once the client is there, so this message is a safeguard.
    val channel = { id: String -> MatrixChannel(rooms?.client ?: throw ChannelActionFailure("Couldn’t load your settings."), id) }
    LiveHomeScreen(userId, state, open, onYou, { rooms?.retry() }, selectedSpaceId, onSpace,
        onStar = { id, starred -> rooms?.setStarred(id, starred) ?: false },
        collapsedSections = collapsed, onCollapsedSections = { collapsed = it; preferences.collapsedSections = it },
        onInvitation = onInvitation,
        onNewMessage = onNewMessage,
        onBrowseChannels = { onChannels(ChannelPage.Browse) }, onCreateChannel = { onChannels(ChannelPage.Create) },
        onMarkUnread = { id, unread ->
            val snapshots = if (!unread) onSnapshotRoomThreads(id) else null
            (rooms?.setUnread(id, unread) ?: false).also {
                if (it && !unread) {
                    PushNotifications(context).clear(id)
                    feed?.markRoomRead(id)
                    onRoomMarkedRead(id, snapshots)
                }
            }
        },
        onMarkAllRead = { ids ->
            val snapshots = ids.associateWith(onSnapshotRoomThreads)
            (rooms?.markAllRead(ids) ?: ids).also { failed ->
                (ids - failed.toSet()).forEach { id ->
                    PushNotifications(context).clear(id)
                    feed?.markRoomRead(id)
                    onRoomMarkedRead(id, snapshots[id])
                }
            }
        },
        onNotifications = { id -> channel(id).notifications() },
        onSetNotifications = { id, choice -> channel(id).setNotifications(choice) },
        later = { later(follow) },
        search = { onClose ->
            val messages = search?.state?.collectAsState()?.value ?: MessageSearchState()
            val inScope = remember(state.rooms, selectedSpaceId) {
                state.rooms.filter { WorkspaceMembership.includes(it.direct, it.spaceIds, selectedSpaceId) }
            }
            val context = LocalContext.current
            val recentStore = remember(context, userId) { RecentSearchStore(context, userId) }
            var recents by remember(recentStore) { mutableStateOf(recentStore.recents) }
            DisposableEffect(Unit) { onDispose { pendingJump?.cancel() } }
            SearchScreen(inScope, userId, messages, { query -> if (query == null) search?.clear() else search?.search(query) },
                { search?.loadMore() }, { hit ->
                    state.rooms.firstOrNull { it.id == hit.roomId }?.let { room -> follow(room, hit.eventId) }
                }, recents, { recents = recentStore.add(it) }, people?.results?.collectAsState()?.value ?: PeopleSearchState(),
                { people?.search(it) }, { onPerson(it.id, it.name) }, { pendingJump?.cancel(); onClose() }, open)
        }, userAvatarUrl = userAvatarUrl, activityCount = {
            // As the Activity list is scoped; invitations show on Home whatever the workspace, so they all count.
            val inScope = state.rooms.filter { WorkspaceMembership.includes(it.direct, it.spaceIds, selectedSpaceId) }
            ActivityBadge.count(inScope.map { RoomUnread(mentions = it.mentions) } + state.invitations.map { RoomUnread(membership = "invite") },
                activityItems?.value.orEmpty().inWorkspace(state.rooms, selectedSpaceId))
        }, activity = activity)
}

/** Collects Activity here, so a new item recomposes only its tab. An item opens at its message. */
@Composable
private fun LiveActivity(activity: MatrixActivity?, rooms: MatrixRooms?, threads: MatrixWorkspace?,
    selectedSpaceId: String?, threadFeed: ThreadFeedState, onOpenActivityItem: (ai.nuanu.slatrix.core.ActivityItem, RoomSummary) -> Unit,
    openRoomId: String?, openConversation: MatrixConversation?,
    onInvitation: (String) -> Unit, onOpenRoom: (RoomSummary) -> Unit, onThreadsShown: () -> Unit,
    onMarkAllThreadsRead: () -> Unit,
    onThreadRooms: (List<RoomSummary>) -> Unit) {
    val all = activity?.items?.collectAsState()?.value.orEmpty()
    val roomState = rooms?.state?.collectAsState()?.value
    val known = roomState?.rooms.orEmpty()
    val invitations = roomState?.invitations.orEmpty()
    val openUnreadThreadRoots by remember(openConversation) {
        openConversation?.state?.map { it.unreadThreadRoots }?.distinctUntilChanged() ?: flowOf(emptySet())
    }.collectAsState(emptySet())
    fun room(id: String) = known.firstOrNull { it.id == id }
    val inScope = remember(known, selectedSpaceId) { known.filter { WorkspaceMembership.includes(it.direct, it.spaceIds, selectedSpaceId) } }
    val mentionRooms = remember(inScope) { inScope.filter { it.mentions > 0 } }
    val items = remember(all, known, selectedSpaceId) { all.inWorkspace(known, selectedSpaceId).readWith(known) }
    val hasUnreadThreads = remember(inScope, items, threadFeed.items, openRoomId, openUnreadThreadRoots) {
        ThreadUnreadPolicy.hasUnreadThreads(inScope, items, threadFeed.items, openRoomId, openUnreadThreadRoots)
    }
    LaunchedEffect(activity, rooms) {
        val client = rooms?.client ?: return@LaunchedEffect
        val act = activity ?: return@LaunchedEffect
        val loaded = rooms.state.first { !it.loading }.rooms
        if (loaded.isNotEmpty()) act.backfillFromServer(client, loaded)
        act.reconcileReceipts(client)
        while (true) {
            kotlinx.coroutines.delay(5_000L)
            if (act.items.value.any { it.unread }) act.reconcileReceipts(client)
        }
    }
    ActivityScreen(items, { item -> room(item.roomId)?.let { onOpenActivityItem(item, it) } },
        { thread -> room(thread.roomId)?.let { threads?.open(it, thread) } },
        invitations = invitations, mentionRooms = mentionRooms, onOpenInvitation = onInvitation, onOpenRoom = onOpenRoom,
        hasUnreadThreads = hasUnreadThreads) { onOpenThread, unreadOnly ->
        // Asks for the feed only while the Threads filter shows, and refreshes receipts on each visit to Threads.
        LaunchedEffect(Unit) { onThreadsShown() }
        LaunchedEffect(inScope) { onThreadRooms(inScope) }
        ThreadsFeed(threadFeed, unreadOnly, onMarkAllRead = onMarkAllThreadsRead, onOpenThread = onOpenThread)
    }
}

internal enum class ChannelPage { Browse, Create }

/** Resolves a tapped notification's message (following reactions) and thread root before jumping to it. */
internal suspend fun openNotification(target: NotificationTarget, room: RoomSummary, workspace: MatrixWorkspace,
    threads: MatrixWorkspace?, clearOverlays: () -> Unit = {}) {
    val (eventId, resolvedRoot) = workspace.notificationTargetOf(room.id, target.eventId)
    val threadRoot = resolvedRoot ?: target.threadRoot
    clearOverlays()
    workspace.jumpTo(room, eventId, threadRoot)
    if (threadRoot != null) threads?.open(room, threadRoot, at = eventId) else threads?.back()
}
