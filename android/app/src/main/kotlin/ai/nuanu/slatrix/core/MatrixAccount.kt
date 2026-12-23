package ai.nuanu.slatrix.core

import ai.nuanu.slatrix.BuildConfig
import android.util.Base64
import java.io.File
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.ClientDelegate
import org.matrix.rustcomponents.sdk.ClientBuilder
import org.matrix.rustcomponents.sdk.ClientException
import org.matrix.rustcomponents.sdk.ClientSessionDelegate
import org.matrix.rustcomponents.sdk.OAuthConfiguration
import org.matrix.rustcomponents.sdk.Session
import org.matrix.rustcomponents.sdk.SlidingSyncVersionBuilder
import org.matrix.rustcomponents.sdk.SqliteStoreBuilder
import org.matrix.rustcomponents.sdk.SsoHandler
import org.matrix.rustcomponents.sdk.TaskHandle
import uniffi.matrix_sdk.OAuthAuthorizationData
import uniffi.matrix_sdk_common.BackgroundTaskFailureReason

/** How the server ended a session: [Soft] keeps its device, which signing in again continues; [Hard] deleted it. */
enum class SessionExpiry { Soft, Hard }

/** Someone whose session expired, signing in again; their [unsent] messages go with the old device. */
data class ReturningUser(val userId: String, val unsent: Int, val deviceGone: Boolean)

/** An expired session's [drafts], to carry over when signing in again can't go on with its store, and how many messages wait in it. */
data class Left(val drafts: List<KeptDraft>, val unsent: Int)

data class SignInOptions(val homeserver: String, val password: Boolean, val sso: Boolean, val oauth: Boolean,
    val returning: ReturningUser? = null)

sealed interface AccountState {
    data object SignedOut : AccountState
    data class Connecting(val restoring: Boolean = false, val options: SignInOptions? = null) : AccountState
    data class ChooseMethod(val options: SignInOptions) : AccountState
    data class BrowserSignIn(val url: String, val options: SignInOptions, val attemptId: String) : AccountState {
        override fun toString() = "BrowserSignIn(redacted)"
    }
    data class Connected(val client: Client, val userId: String, val warning: String? = null,
        val expiry: SessionExpiry? = null) : AccountState
    data class Failed(val message: String, val canRetryRestore: Boolean, val options: SignInOptions? = null,
        val restoreFailed: Boolean = false) : AccountState
}

class MatrixAccount(
    private val scope: CoroutineScope,
    private val store: SessionStore,
    private val rootDirectory: File,
    private val oauthConfiguration: OAuthConfiguration,
    /** What an account leaves on the device beside its store. */
    private val files: List<File> = emptyList(),
    /** Clears what else shows or keeps its words: alerts, reminders, searches. */
    private val clearTraces: suspend () -> Unit = {},
    private val onSignOut: suspend (Client) -> Unit = {},
    /** What an expired session's store holds once its workspace has closed. */
    private val readLeft: suspend (Client) -> Left = { Left(emptyList(), 0) },
    private val clientFactory: suspend (String, String, String, Boolean, ClientSessionDelegate) -> Client =
        { homeserver, storeId, storeKey, restoring, delegate ->
            val directory = File(rootDirectory, storeId)
            val data = File(directory, "data").apply { check(isDirectory || mkdirs()) }
            val cache = File(directory, "cache").apply { check(isDirectory || mkdirs()) }
            val search = File(directory, "search").apply { check(isDirectory || mkdirs()) }
            val builder = if (restoring) {
                ClientBuilder().homeserverUrl(homeserver).slidingSyncVersionBuilder(SlidingSyncVersionBuilder.NATIVE)
            } else {
                ClientBuilder().serverNameOrHomeserverUrl(homeserver)
                    .slidingSyncVersionBuilder(SlidingSyncVersionBuilder.DISCOVER_NATIVE)
            }
            builder.sqliteStore(SqliteStoreBuilder(data.path, cache.path).key(Base64.decode(storeKey, Base64.NO_WRAP)))
                .withSearchIndexStore(search.path, storeKey)
                .enableAutomaticBackPagination(true)
                .setSessionDelegate(delegate)
                .threadsEnabled(true, false)
                .build()
        },
) {
    private val lock = Any()
    private val mutableState = MutableStateFlow<AccountState>(AccountState.SignedOut)
    val state: StateFlow<AccountState> = mutableState.asStateFlow()
    private var generation = 0L
    private var operation: Job? = null
    private var operationSerial = 0L
    private var pending: Attempt? = null
    private var connected: Attempt? = null
    private var options: SignInOptions? = null
    private var returning: Returning? = null
    private var cleanup: Job? = null

    init { scope.coroutineContext[Job]?.invokeOnCompletion { cancel() } }

    fun selectHomeserver(server: String) {
        synchronized(lock) {
            if (operation?.isActive == true || connected != null || pending != null) return
        }
        runOperation {
            val homeserver = validatedHomeserver(server)
            val attempt = freshAttempt(it, homeserver)
            val discovered = discover(attempt)
            checkOwner(it)
            synchronized(lock) {
                checkOwner(it)
                options = discovered
                operation = null
                mutableState.value = AccountState.ChooseMethod(discovered)
            }
        }
    }

    private suspend fun discover(attempt: Attempt): SignInOptions = attempt.client.homeserverLoginDetails().use { details ->
        SignInOptions(validatedHomeserver(details.url()), details.supportsPasswordLogin(), details.supportsSsoLogin(),
            details.supportsOauthLogin())
    }.also { require(it.password || it.sso || it.oauth) }

    /** Says a workspace is open on [client] until the returned job completes, by when it has saved its drafts. */
    fun hold(client: Client): CompletableJob = Job().also { hold ->
        synchronized(lock) { connected?.takeIf { it.client === client }?.holds?.add(hold) }
    }

    /**
     * Asks the server how to sign in again while the expired session's workspace stays open; false when it can't. The
     * session stays saved until its user is back, so backing out, or a restart on the way, finds everything as it was.
     */
    suspend fun signInAgain(): Boolean {
        val asking = synchronized(lock) {
            val old = connected ?: return true
            if (operation?.isActive == true || (mutableState.value as? AccountState.Connected)?.expiry == null) return true
            val owner = generation
            // Not the caller's own coroutine: the screen it asks from leaves once the server has answered.
            scope.async(Dispatchers.IO, start = CoroutineStart.LAZY) {
                try {
                    val saved = checkNotNull(store.load())
                    val discovered = discover(buildAttempt(owner, validatedHomeserver(saved.session.homeserverUrl), null))
                    val gone = synchronized(lock) {
                        checkOwner(owner)
                        val gone = (mutableState.value as AccountState.Connected).expiry == SessionExpiry.Hard
                        returning = Returning(saved, gone, saved.drafts)
                        connected = null
                        mutableState.value = AccountState.Connecting(options = discovered.copy(returning = ReturningUser(saved.session.userId, 0, gone)))
                        gone
                    }
                    // Only a closed workspace can't be written in any more.
                    val left = withContext(NonCancellable) {
                        try { old.holds.joinAll(); readLeft(old.client) } finally { dispose(old) }
                    }
                    synchronized(lock) {
                        checkOwner(owner)
                        returning = Returning(saved, gone, saved.drafts + left.drafts)
                        operation = null
                        options = discovered.copy(returning = ReturningUser(saved.session.userId, left.unsent, gone))
                        mutableState.value = AccountState.ChooseMethod(options!!)
                    }
                    true
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    val failed = synchronized(lock) {
                        if (owner != generation) null else pending.also { pending = null; operation = null }
                    }
                    if (failed != null) withContext(NonCancellable) { dispose(failed) }
                    if (synchronized(lock) { owner == generation && returning != null }) cancel()
                    false
                }
            }.also { operation = it; it.start() }
        }
        return asking.await()
    }

    fun signIn(username: String, password: String) {
        val selected = synchronized(lock) { options } ?: return
        runOperation {
            require(selected == synchronized(lock) { options })
            val user = selected.returning?.userId ?: username.trim()
            require(selected.password && !selected.oauth && user.isNotEmpty() && password.isNotEmpty())
            val attempt = signInAttempt(it, selected)
            attempt.client.login(user, password, "Slatrix · Android", attempt.deviceId)
            finish(attempt)
        }
    }

    fun signInWithBrowser() {
        val selected = synchronized(lock) { options } ?: return
        runOperation {
            require(selected == synchronized(lock) { options })
            require(selected.oauth || selected.sso)
            // Matrix's older single sign-on can't name the device to go on with.
            val attempt = if (selected.oauth) signInAttempt(it, selected) else freshAttempt(it, selected.homeserver)
            val redirect = callbackRoute()
            val url = if (selected.oauth) {
                val authorization = attempt.client.urlForOauth(oauthConfiguration, null,
                    selected.returning?.let { user -> "mxid:${user.userId}" }, attempt.deviceId, null)
                attempt.oauth = authorization
                authorization.loginUrl()
            } else {
                val nonce = Base64.encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) }, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
                attempt.nonce = nonce
                val handler = attempt.client.startSsoLogin("$redirect?state=$nonce", null)
                attempt.sso = handler
                handler.url()
            }
            val browser = URI(url)
            require(browser.scheme == "https" && !browser.host.isNullOrEmpty() && browser.rawUserInfo == null)
            synchronized(lock) {
                checkOwner(it)
                operation = null
                mutableState.value = AccountState.BrowserSignIn(url, selected, attempt.storeId)
            }
        }
    }

    fun handleCallback(url: String) {
        val attempt = synchronized(lock) {
            pending?.takeIf { mutableState.value is AccountState.BrowserSignIn }
        }
        if (attempt == null) {
            synchronized(lock) {
                if (connected == null && returning == null && operation?.isActive != true) {
                    reset(AccountState.Failed("Sign-in expired. Choose your server and try again.", false))
                }
            }
            return
        }
        runOperation {
            checkOwner(attempt.owner)
            require(validCallbackRoute(url))
            if (attempt.oauth != null) {
                attempt.client.loginWithOauthCallback(url)
                attempt.oauth?.close()
                attempt.oauth = null
            } else {
                val nonce = attempt.nonce ?: error("No pending sign-in")
                val states = URI(url).rawQuery.orEmpty().split('&').map { field ->
                    val pair = field.split('=', limit = 2)
                    URLDecoder.decode(pair[0], "UTF-8") to URLDecoder.decode(pair.getOrElse(1) { "" }, "UTF-8")
                }.filter { it.first == "state" }
                require(states.size == 1 && MessageDigest.isEqual(states.single().second.toByteArray(), nonce.toByteArray()))
                attempt.sso!!.finish(url)
                attempt.sso?.close()
                attempt.sso = null
                attempt.nonce = null
            }
            finish(attempt)
        }
    }

    fun restore() = runOperation(restoring = true) { owner ->
        val saved = store.load()
        checkOwner(owner)
        if (saved == null) {
            // A process that died signing out may have left some of it.
            clearDevice()
            synchronized(lock) { checkOwner(owner); operation = null; mutableState.value = AccountState.SignedOut }
        } else {
            val attempt = buildAttempt(owner, validatedHomeserver(saved.session.homeserverUrl), saved)
            attempt.client.restoreSession(saved.session)
            finish(attempt)
        }
    }

    /** Moves the draft carried over for a conversation into it with [save], and forgets it only then. */
    suspend fun claimDraft(roomId: String, threadRoot: String?, save: suspend (KeptDraft) -> Unit): KeptDraft? {
        val persistence = synchronized(lock) { connected?.persistence } ?: return null
        val draft = persistence.drafts.firstOrNull { it.roomId == roomId && it.threadRoot == threadRoot } ?: return null
        save(draft)
        persistence.forget(draft)
        return draft
    }

    suspend fun backgroundSession(): AccountState.Connected? {
        if ((state.value as? AccountState.Failed)?.restoreFailed == true) restore()
        val current = state.first { it !is AccountState.Connecting }
        // A saved session that failed to restore is not a signed-out account: durable work must retry it.
        check(current !is AccountState.Failed || !current.canRetryRestore) { "Session temporarily unavailable" }
        return current as? AccountState.Connected
    }

    /** Backs out of signing in; someone whose session expired returns to it. */
    fun cancel() {
        val back = synchronized(lock) { returning != null }
        reset(if (back) AccountState.Connecting(restoring = true) else AccountState.SignedOut)
        if (back) restore()
    }

    fun signOut() = reset(AccountState.Connecting(), signingOut = true)

    private fun reset(nextState: AccountState, signingOut: Boolean = false) = synchronized(lock) {
        generation++
        val owner = generation
        val oldJob = operation
        val oldAttempts = listOfNotNull(pending, connected)
        val signedIn = connected
        operation = null
        oldAttempts.forEach { it.persistence.deactivate() }
        pending = null
        connected = null
        options = null
        returning = null
        mutableState.value = nextState
        oldJob?.cancel()
        if (oldAttempts.isEmpty() && !signingOut) return@synchronized
        cleanup = scope.launch(start = CoroutineStart.UNDISPATCHED) {
            withContext(NonCancellable + Dispatchers.IO) {
                oldJob?.join()
                val stores = if (signingOut) rootDirectory.listFiles().orEmpty() else emptyArray()
                val cleared = signingOut && runCatching { store.clear() }.isSuccess
                // Before anyone else can sign in, and before a server that may be slow to answer.
                if (cleared) {
                    // A workspace saves as it closes.
                    signedIn?.holds?.joinAll()
                    clearDevice()
                }
                if (signingOut) synchronized(lock) {
                    if (owner == generation) mutableState.value = if (cleared) AccountState.SignedOut
                        else AccountState.Failed("Couldn’t sign out.", canRetryRestore = true)
                }
                if (cleared && signedIn != null) {
                    runCatching { onSignOut(signedIn.client) }
                    runCatching { signedIn.client.logout() }
                }
                oldAttempts.forEach { dispose(it) }
                // Again, for what the client wrote until it closed; a session still saved keeps its store.
                if (cleared) stores.forEach { it.deleteRecursively() }
            }
        }
    }

    /** With no session saved, nothing of an account stays on the device. */
    private suspend fun clearDevice() {
        // First, since a process that dies among the files mustn't leave a reminder to show a message.
        quietly { clearTraces() }
        (rootDirectory.listFiles().orEmpty().toList() + files).forEach { it.deleteRecursively() }
    }

    private fun runOperation(restoring: Boolean = false, block: suspend (Long) -> Unit) {
        synchronized(lock) {
            if (operation?.isActive == true || connected != null) return
            val owner = generation
            val serial = ++operationSerial
            mutableState.value = AccountState.Connecting(restoring, options)
            operation = scope.launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
                try {
                    block(owner)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    val failed = synchronized(lock) {
                        if (owner != generation) null else {
                            val saved = error is SavedSessionUnavailable || restoring
                            operation = null
                            mutableState.value = AccountState.Failed(
                                if (error is WrongAccount) "You signed in as someone else. Sign in as ${error.expected}."
                                else if (saved) "Couldn’t restore your session. Try again."
                                else if (options == null) "Couldn’t connect to this server. Try again or choose another server."
                                else "Couldn’t sign in. Check your details and try again.",
                                saved, options, restoreFailed = restoring,
                            )
                            pending.also { pending = null; it?.persistence?.deactivate() }
                        }
                    }
                    if (failed != null) withContext(NonCancellable) { dispose(failed) }
                } finally {
                    synchronized(lock) { if (owner == generation && serial == operationSerial) operation = null }
                }
            }.also { it.start() }
        }
    }

    private suspend fun freshAttempt(owner: Long, homeserver: String): Attempt {
        synchronized(lock) { pending?.let { checkOwner(owner); return it } }
        val saved = try { store.load() } catch (_: Exception) { throw SavedSessionUnavailable() }
        if (saved != null && saved.storeId != synchronized(lock) { returning }?.saved?.storeId) throw SavedSessionUnavailable()
        return buildAttempt(owner, homeserver, null)
    }

    /** A client to sign in with: over the expired session's store while its device can go on, or else over a new one. */
    private suspend fun signInAttempt(owner: Long, selected: SignInOptions): Attempt {
        val back = synchronized(lock) { returning }?.takeUnless { it.deviceGone } ?: return freshAttempt(owner, selected.homeserver)
        val asked = synchronized(lock) { checkOwner(owner); pending.also { pending = null } }
        asked?.let { dispose(it) }
        return buildAttempt(owner, selected.homeserver, back.saved, signingIn = true)
    }

    private suspend fun buildAttempt(owner: Long, homeserver: String, saved: StoredSession?, signingIn: Boolean = false): Attempt {
        // A client backed out of a moment ago may still hold this store.
        if (saved != null) cleanup?.join()
        val storeId = saved?.storeId ?: UUID.randomUUID().toString()
        val storeKey = saved?.storeKey ?: Base64.encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) }, Base64.NO_WRAP)
        val persistence = Persistence(owner, storeId, storeKey, saved?.takeUnless { signingIn })
        var client: Client? = null
        try {
            client = clientFactory(homeserver, storeId, storeKey, saved != null, persistence)
            val attempt = Attempt(owner, storeId, client, persistence, fresh = saved == null || signingIn,
                deviceId = saved?.session?.deviceId)
            synchronized(lock) { checkOwner(owner); pending = attempt }
            return attempt
        } catch (error: Exception) {
            synchronized(lock) { persistence.deactivate() }
            client?.close()
            cleanFreshStore(storeId, fresh = saved == null)
            throw error
        }
    }

    private suspend fun finish(attempt: Attempt) {
        checkOwner(attempt.owner)
        val session = attempt.client.session()
        val back = synchronized(lock) { returning }
        val sameStore = back?.saved?.storeId == attempt.storeId
        if (back != null && session.userId != back.saved.session.userId) {
            runCatching { attempt.client.logout() }
            throw WrongAccount(back.saved.session.userId)
        }
        synchronized(lock) {
            checkOwner(attempt.owner)
            // A refresh can land between reading the session and saving it.
            if (attempt.fresh) attempt.persistence.persist(attempt.persistence.cached ?: session,
                (if (sameStore) back?.saved?.drafts else back?.drafts).orEmpty())
            // Without it a revoked session keeps working offline; sign-in has already succeeded either way.
            attempt.authErrorSubscription = runCatching {
                attempt.client.setDelegate(object : ClientDelegate {
                    override fun didReceiveAuthError(isSoftLogout: Boolean) {
                        synchronized(lock) {
                            val current = mutableState.value as? AccountState.Connected
                            if (connected !== attempt || current == null || current.expiry == SessionExpiry.Hard) return
                            mutableState.value = current.copy(expiry = if (isSoftLogout) SessionExpiry.Soft else SessionExpiry.Hard)
                        }
                    }
                    override fun onBackgroundTaskErrorReport(taskName: String, error: BackgroundTaskFailureReason) = Unit
                })
            }.getOrNull()
            pending = null
            returning = null
            connected = attempt
            operation = null
            mutableState.value = AccountState.Connected(attempt.client, session.userId, attempt.persistence.warning)
        }
        if (back != null && !sameStore) File(rootDirectory, back.saved.storeId).deleteRecursively()
    }

    private suspend fun dispose(attempt: Attempt) {
        synchronized(lock) {
            if (attempt.disposed) return
            attempt.disposed = true
            attempt.persistence.deactivate()
        }
        attempt.authErrorSubscription?.cancel()
        try { attempt.oauth?.let { attempt.client.abortOauthAuth(it) } } catch (_: Exception) { }
        attempt.oauth?.close()
        attempt.sso?.close()
        attempt.client.close()
        cleanFreshStore(attempt.storeId, attempt.fresh)
    }

    private fun cleanFreshStore(storeId: String, fresh: Boolean) {
        if (!fresh) return
        val referenced = try { store.load()?.storeId } catch (_: Exception) { return }
        if (referenced != storeId) File(rootDirectory, storeId).deleteRecursively()
    }

    private fun checkOwner(owner: Long) {
        scope.coroutineContext.ensureActive()
        synchronized(lock) { if (owner != generation) throw CancellationException() }
    }

    private inner class Attempt(val owner: Long, val storeId: String, val client: Client, val persistence: Persistence, val fresh: Boolean,
        /** The device this signs in to again; null for a new one. */
        val deviceId: String?) {
        var oauth: OAuthAuthorizationData? = null
        var sso: SsoHandler? = null
        var nonce: String? = null
        // Dropping the handle ends the subscription, and the subscription keeps the client alive.
        var authErrorSubscription: TaskHandle? = null
        var disposed = false
        val holds = mutableListOf<Job>()
    }

    private class SavedSessionUnavailable : Exception()

    private class WrongAccount(val expected: String) : Exception()

    /** The expired session someone is signing in again to, with the [drafts] to carry over when its store can't go on. */
    private class Returning(val saved: StoredSession, val deviceGone: Boolean, val drafts: List<KeptDraft>)

    private inner class Persistence(
        private val owner: Long,
        private val storeId: String,
        private val storeKey: String,
        initial: StoredSession?,
    ) : ClientSessionDelegate {
        private var active = true
        var cached = initial?.session?.copy()
            private set
        private var saved = initial != null
        var drafts = initial?.drafts.orEmpty()
            private set
        var warning: String? = null
            private set

        override fun retrieveSessionFromKeychain(userId: String): Session = synchronized(lock) {
            if (!active || owner != generation || cached?.userId != userId) {
                throw ClientException.Generic("Stored session is unavailable.", null)
            }
            cached!!.copy()
        }

        override fun saveSessionInKeychain(session: Session) {
            synchronized(lock) {
                if (!active || owner != generation) return
                cached = session.copy()
                if (!saved) return
                try {
                    persist(session)
                    warning = null
                } catch (_: Exception) {
                    warning = "Couldn’t save your session. Keep Slatrix open."
                }
                val current = mutableState.value
                if (current is AccountState.Connected) mutableState.value = current.copy(warning = warning)
            }
        }

        fun deactivate() { active = false }

        fun persist(session: Session, drafts: List<KeptDraft> = this.drafts) {
            if (!saved) store.load()?.let { if (it.storeId != returning?.saved?.storeId) throw SavedSessionUnavailable() }
            store.save(StoredSession(session.copy(), storeId, storeKey, drafts))
            cached = session.copy()
            this.drafts = drafts
            saved = true
        }

        fun forget(draft: KeptDraft) = synchronized(lock) {
            // Unsaved, it's only offered again to a conversation that by then holds its own.
            if (active) runCatching { persist(cached!!, drafts - draft) }
        }
    }

    private fun callbackRoute(): String {
        val uri = URI(oauthConfiguration.redirectUri)
        require(uri.scheme != null && uri.rawQuery == null && uri.rawFragment == null && uri.rawUserInfo == null)
        return uri.toString()
    }

    private fun validCallbackRoute(url: String): Boolean {
        val expected = URI(callbackRoute())
        val actual = URI(url)
        return actual.scheme == expected.scheme && actual.rawAuthority == expected.rawAuthority &&
            actual.rawPath == expected.rawPath && actual.rawFragment == null
    }

    private fun validatedHomeserver(input: String): String {
        val trimmed = input.trim()
        val value = if (trimmed.contains("://")) trimmed else "https://$trimmed"
        val uri = URI(value)
        // A debug build also signs in to a test server on its own device, which android/tests/reading.py runs against.
        val test = BuildConfig.DEBUG && uri.scheme == "http" && uri.host == "127.0.0.1"
        require((uri.scheme == "https" || test) && !uri.host.isNullOrEmpty() && uri.rawUserInfo == null &&
            uri.rawQuery == null && uri.rawFragment == null)
        return value.trimEnd('/')
    }
}
