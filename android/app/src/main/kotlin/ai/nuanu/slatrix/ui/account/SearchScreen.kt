package ai.nuanu.slatrix.ui.account

import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.IconButton
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.Icons
import androidx.compose.foundation.shape.CircleShape
import ai.nuanu.slatrix.core.ConversationSearch
import ai.nuanu.slatrix.core.MessageSearchQuery
import ai.nuanu.slatrix.core.MessageSearchState
import ai.nuanu.slatrix.core.PeopleSearchState
import ai.nuanu.slatrix.core.Person
import ai.nuanu.slatrix.core.RecentSearches
import ai.nuanu.slatrix.core.RoomSummary
import ai.nuanu.slatrix.core.SearchHit
import ai.nuanu.slatrix.ui.designsystem.ListHeading
import ai.nuanu.slatrix.ui.designsystem.SlackIcons
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import ai.nuanu.slatrix.ui.designsystem.time
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle

/**
 * Slack's Search tab: the field takes focus as the tab opens and offers your [recents]; typing lists matching channels
 * and people, and searching lists the messages the index matched, telling [onSearched] what was searched. [rooms] are the
 * conversations in scope, so hits elsewhere stay out.
 */
@Composable
fun SearchScreen(rooms: List<RoomSummary>, me: String, messages: MessageSearchState, onSearch: (MessageSearchQuery?) -> Unit,
    onMore: () -> Unit, onMessage: (SearchHit) -> Unit, recents: List<String> = emptyList(), onSearched: (String) -> Unit = {},
    people: PeopleSearchState = PeopleSearchState(), onPeopleQuery: (String) -> Unit = {}, onPerson: (Person) -> Unit = {},
    onClose: (() -> Unit)? = null, onRoom: (String) -> Unit) {
    var text by rememberSaveable { mutableStateOf("") }
    var submitted by rememberSaveable { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    // Coming back to results leaves the keyboard down, so it doesn't cover them; after the process was gone, it asks again.
    LaunchedEffect(Unit) {
        if (!submitted) {
            focus.requestFocus()
            keyboard?.show()
            if (text.isNotBlank()) onPeopleQuery(text)
        }
        else if (messages.query == null) onSearch(MessageSearchQuery.parse(text, rooms, me))
    }
    val submit = {
        if (text.isNotBlank()) {
            onSearch(MessageSearchQuery.parse(text, rooms, me))
            onSearched(text)
            submitted = true
            focusManager.clearFocus()
        }
    }
    val searchRecent = { recent: String -> text = recent; submit() }
    Column(Modifier.fillMaxSize().statusBarsPadding()) {
        SearchField(text, { value ->
            text = value
            if (submitted) { submitted = false; onSearch(null) }
            onPeopleQuery(value)
        }, submit, Modifier.focusRequester(focus), onClose = onClose)
        when {
            submitted -> MessageResults(text.trim(), rooms, messages, onMore, onMessage)
            text.isNotBlank() -> Suggestions(text, rooms, RecentSearches.offered(text, recents), people.people, submit, searchRecent, onPerson, onRoom)
            else -> LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = UiMetrics.GapSmall)) {
                val offered = RecentSearches.offered(text, recents)
                if (offered.isNotEmpty()) item { SearchSection("Recent searches") }
                items(offered, key = { it }) { RecentRow(it, searchRecent) }
                // Slack opens Search on where you've been, so it is never blank.
                val active = rooms.filter { it.latest != null }.sortedByDescending { it.latest?.timestamp }.take(SuggestionCount)
                if (active.isNotEmpty()) item { SearchSection("Recent conversations") }
                items(active, key = { "room ${it.id}" }) { RoomSuggestion(it, onRoom) }
            }
        }
    }
}

@Composable
internal fun SearchField(text: String, onText: (String) -> Unit, onSubmit: () -> Unit, modifier: Modifier, placeholder: String = "Search",
    onClose: (() -> Unit)? = null) {
    val colors = SlatrixTheme.colors
    BasicTextField(text, onText, modifier.fillMaxWidth().padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapSmall),
        singleLine = true, textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.textPrimary),
        cursorBrush = SolidColor(colors.accent),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { onSubmit() }),
        decorationBox = { field ->
            // Material's search bar; opened over Home, it leads with the way back.
            Row(Modifier.fillMaxWidth().heightIn(min = UiMetrics.SearchBar).clip(CircleShape).background(colors.raised)
                .padding(start = if (onClose == null) UiMetrics.GapLarge else UiMetrics.GapTiny), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapMedium)) {
                if (onClose == null) Icon(SlackIcons.Search, null, Modifier.size(UiMetrics.LargeIcon), tint = colors.textSecondary)
                else IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back", tint = colors.textSecondary) }
                Box(Modifier.weight(1f)) {
                    if (text.isEmpty()) Text(placeholder, style = MaterialTheme.typography.bodyLarge, color = colors.textSecondary)
                    field()
                }
                if (text.isNotEmpty()) {
                    // As tall as the field, so the target is bigger than the glyph without growing the field.
                    Box(Modifier.size(UiMetrics.Touch).clickable(role = Role.Button) { onText("") }
                        .semantics { contentDescription = "Clear" }, contentAlignment = Alignment.Center) {
                        Icon(SlackIcons.Close, null, Modifier.size(UiMetrics.Icon), tint = colors.textSecondary)
                    }
                }
            }
        })
}

@Composable
private fun Suggestions(text: String, rooms: List<RoomSummary>, recents: List<String>, directory: List<Person>, onSubmit: () -> Unit,
    onRecent: (String) -> Unit, onPerson: (Person) -> Unit, onRoom: (String) -> Unit) {
    val channels = remember(text, rooms) { ConversationSearch.results(rooms.filterNot { it.direct }, text).take(SuggestionCount) }
    val people = remember(text, rooms) { ConversationSearch.results(rooms.filter { it.direct }, text).take(SuggestionCount) }
    // Then the server's directory.
    val others = remember(directory) { directory.take(SuggestionCount) }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = UiMetrics.GapSmall)) {
        item {
            SearchRow(onSubmit) {
                Icon(SlackIcons.Search, null, Modifier.size(UiMetrics.Icon), tint = SlatrixTheme.colors.textSecondary)
                Spacer(Modifier.width(UiMetrics.GapLarge))
                Text("Search for “${text.trim()}”", Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        items(recents, key = { "recent-$it" }) { RecentRow(it, onRecent) }
        if (channels.isNotEmpty()) {
            item { SearchSection("Channels") }
            items(channels, key = { it.id }) { RoomSuggestion(it, onRoom) }
        }
        if (people.isNotEmpty() || others.isNotEmpty()) item { SearchSection("People") }
        items(people, key = { it.id }) { RoomSuggestion(it, onRoom) }
        items(others, key = { "person ${it.id}" }) { person ->
            SearchRow({ onPerson(person) }) {
                Lead { LiveAvatar(person.name, leadSize(), person.avatarUrl) }
                Spacer(Modifier.width(UiMetrics.GapMedium))
                // The Matrix ID tells namesakes apart, and someone you have a conversation with from their profile.
                Text(buildAnnotatedString {
                    append(person.name)
                    withStyle(SpanStyle(color = SlatrixTheme.colors.textSecondary)) { append("  ${person.id}") }
                }, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = SlatrixTheme.colors.textBody, maxLines = 1,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun MessageResults(text: String, rooms: List<RoomSummary>, messages: MessageSearchState, onMore: () -> Unit,
    onMessage: (SearchHit) -> Unit) {
    val hits = remember(messages.hits, rooms) { messages.hits.filter { hit -> rooms.any { it.id == hit.roomId } } }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = UiMetrics.GapSmall)) {
        items(hits, key = { it.roomId + it.eventId }) { hit ->
            MessageHit(hit, rooms.firstOrNull { it.id == hit.roomId }, messages.query) { onMessage(hit) }
        }
        when {
            messages.error != null -> item { SearchNote(messages.error) }
            messages.loading -> item { ConnectionIndicator(true, null) }
            // Asks for the next page as the end comes into view; a page with no hits here asks for the one after.
            !messages.endReached -> item { LaunchedEffect(messages.hits.size, messages.loading) { if (!messages.loading) onMore() } }
            hits.isEmpty() && messages.indexing -> item { SearchNote("Indexing recent messages…") }
            hits.isEmpty() -> item { SearchNote("No results for “$text”") }
        }
    }
}

/** A matched message as Slack lists it: where it was, who wrote it and when, then the message with its matches marked. */
@Composable
private fun MessageHit(hit: SearchHit, room: RoomSummary?, query: MessageSearchQuery?, onClick: () -> Unit) {
    val colors = SlatrixTheme.colors
    val body = remember(hit.body, query, colors) {
        buildAnnotatedString {
            var at = 0
            for (range in query?.highlights(hit.body).orEmpty()) {
                append(hit.body.substring(at, range.first))
                withStyle(SpanStyle(fontWeight = FontWeight.Bold, background = colors.highlight)) { append(hit.body.substring(range)) }
                at = range.last + 1
            }
            append(hit.body.substring(at))
        }
    }
    Row(Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick)
        .padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapSmall),
        horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapMedium)) {
        LiveAvatar(hit.senderName, UiMetrics.ListAvatar,
            hit.senderAvatarUrl)
        Column(Modifier.weight(1f)) {
            Text(room?.let { if (it.direct) it.name else "#${it.name}" }.orEmpty(), style = MaterialTheme.typography.bodySmall,
                color = colors.textSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall)) {
                Text(hit.senderName, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.bodyLarge,
                    fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(latestTime(hit.timestamp), style = MaterialTheme.typography.time, color = colors.textSecondary)
            }
            Text(body, style = MaterialTheme.typography.bodyLarge, color = colors.textBody, maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun RecentRow(recent: String, onRecent: (String) -> Unit) {
    SearchRow({ onRecent(recent) }) {
        Icon(SlackIcons.History, null, Modifier.size(UiMetrics.Icon), tint = SlatrixTheme.colors.textSecondary)
        Spacer(Modifier.width(UiMetrics.GapLarge))
        RowTitle(recent)
    }
}

/** A conversation to open: a channel by its #, a person by their picture. */
@Composable
private fun RoomSuggestion(room: RoomSummary, onRoom: (String) -> Unit) {
    SearchRow({ onRoom(room.id) }) {
        Lead {
            if (room.direct) LiveAvatar(room.initials, room.colorIndex, leadSize(), room.avatarUrl)
            else ChannelGlyph(room.isPrivate, SlatrixTheme.colors.textSecondary)
        }
        Spacer(Modifier.width(UiMetrics.GapMedium))
        RowTitle(room.name)
    }
}

@Composable
private fun SearchRow(onClick: () -> Unit, content: @Composable RowScope.() -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = UiMetrics.CompactRow).clickable(role = Role.Button, onClick = onClick)
        .padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapTiny), verticalAlignment = Alignment.CenterVertically) {
        content()
    }
}

@Composable
private fun RowScope.RowTitle(name: String) {
    Text(name, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, color = SlatrixTheme.colors.textBody,
        maxLines = 1, overflow = TextOverflow.Ellipsis)
}

@Composable
private fun SearchSection(label: String) {
    ListHeading(label, Modifier.padding(start = UiMetrics.GapLarge, end = UiMetrics.GapLarge, top = UiMetrics.GapMedium, bottom = UiMetrics.GapTiny))
}

@Composable
private fun SearchNote(text: String) {
    Text(text, Modifier.padding(UiMetrics.GapLarge), style = MaterialTheme.typography.bodyLarge, color = SlatrixTheme.colors.textSecondary)
}

private const val SuggestionCount = 5
