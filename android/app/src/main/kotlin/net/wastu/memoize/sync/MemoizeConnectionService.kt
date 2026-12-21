package net.wastu.memoize.sync

import android.app.Activity
import android.app.Application
import android.content.Context
import android.os.Bundle
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import net.wastu.memoize.data.NoteRepository
import net.wastu.memoize.data.NoteAttachment
import java.io.File
import net.wastu.memoize.ui.AppGraph
import net.wastu.memoize.ui.ConnectionService
import net.wastu.memoize.ui.ConnectionSettings
import net.wastu.memoize.ui.SyncStatus
import java.util.concurrent.TimeUnit

/** Foreground and WorkManager use one active account and the same serialized durable sync engine. */
class MemoizeConnectionService(private val graph: AppGraph, private val allowLoopbackForTests: Boolean = false) : ConnectionService {
    private val context: Context = graph.context.applicationContext
    private val accounts = AccountStore(context, allowLoopbackForTests)
    private val ready = CompletableDeferred<Unit>()
    private val activation = Mutex()
    private val settingsFlow = MutableStateFlow(ConnectionSettings())
    private val statusFlow = MutableStateFlow(SyncStatus("Restoring account…", busy = true))
    override val settings: StateFlow<ConnectionSettings> = settingsFlow
    override val status: StateFlow<SyncStatus> = statusFlow
    private var engine: SyncEngine? = null
    private var activeApi: MemosApi? = null
    private enum class Outcome { SYNCED, RETRY, BLOCKED }
    private var syncJob: Deferred<Outcome>? = null
    private var wakeJob: Job? = null
    private var repeatSync = false
    private var forceRequested = false
    private var currentToken: String? = null
    private var currentServerUri: java.net.URI? = null

    fun authenticatedToken(): String? = currentToken
    fun currentServer(): java.net.URI? = currentServerUri

    init {
        graph.scope.launch {
            try {
                val config = accounts.configuration()
                if (config != null) {
                    val notes = graph.repository.value.forAccount(config.namespace)
                    notes.importLocalDrafts()
                    notes.clearTransientErrors()
                    graph.repository.value = notes
                    settingsFlow.value = ConnectionSettings(config.server, config.user.removePrefix("users/"), connected = true)
                    val credentials = accounts.load()
                    if (credentials != null) {
                        currentToken = credentials.token
                        currentServerUri = java.net.URI.create(config.server)
                        activeApi = MemosClient(config.server, credentials.token, config.user, allowLoopbackForTests)
                        engine = SyncEngine(notes, requireNotNull(activeApi))
                        statusFlow.value = SyncStatus("Saved on this device")
                        registerBackgroundWork()
                    } else statusFlow.value = SyncStatus("Reconnect in Settings to sync. Notes remain on this device.", needsAuthentication = true)
                } else statusFlow.value = SyncStatus()
            } catch (_: Exception) {
                statusFlow.value = SyncStatus("Account could not be restored. Reconnect in Settings; saved notes remain on this device.", needsAuthentication = true)
            } finally { ready.complete(Unit) }
            trigger()
        }
        graph.scope.launch {
            ready.await()
            graph.repository.collectLatest { notes ->
                // Cursor moves invalidate the notes table too. Only a new queue
                // snapshot should schedule work, and typing bursts share a pass.
                notes.changes.map { notes.pending() to notes.attachmentCleanup() }
                    .distinctUntilChanged().collectLatest { (pending, cleanup) ->
                        if (pending.isNotEmpty() || cleanup.isNotEmpty()) {
                            delay(400)
                            trigger()
                        }
                    }
            }
        }
        // Process lifetime, like the graph. A network transition can wake pending
        // work, but cannot override a server deadline or an authentication pause.
        context.getSystemService(ConnectivityManager::class.java)?.registerDefaultNetworkCallback(
            object : ConnectivityManager.NetworkCallback() {
                private var validated: Network? = null
                override fun onLost(network: Network) { if (network == validated) validated = null }
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                    if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                        if (validated == network) validated = null
                        return
                    }
                    if (validated == network) return
                    validated = network
                    graph.scope.launch {
                        ready.await()
                        val active = engine ?: return@launch
                        if (statusFlow.value.offline && active.resumeAfterNetworkChange()) trigger()
                    }
                }
            }
        )
        (context as? Application)?.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityResumed(activity: Activity) { graph.scope.launch { ready.await(); trigger() } }
            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
            override fun onActivityStarted(activity: Activity) {}
            override fun onActivityPaused(activity: Activity) {}
            override fun onActivityStopped(activity: Activity) {}
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
            override fun onActivityDestroyed(activity: Activity) {}
        })
    }

    /** Namespace restoration only; it never waits for authentication or network. */
    suspend fun awaitRepository(): NoteRepository {
        ready.await()
        return graph.repository.value
    }

    /** On-demand downloads use current credentials without exposing tokens or cross-account transport. */
    suspend fun downloadAttachment(repository: NoteRepository, attachment: NoteAttachment, destination: File) {
        ready.await()
        activation.withLock {
            require(repository.account == graph.repository.value.account) { "This file belongs to a different account." }
            val api = activeApi ?: error("Connect in Settings to download this file. Saved originals remain available offline.")
            try { api.download(attachment, destination) }
            catch (error: MemosApiException) {
                if (error.needsAuthentication) {
                    repository.setMetadata("authenticationPaused", "true")
                    statusFlow.value = SyncStatus("Reconnect in Settings to download files. Notes remain on this device.", needsAuthentication = true)
                }
                throw error
            }
        }
    }

    override suspend fun connect(server: String, token: String) {
        ready.await()
        activation.withLock {
            statusFlow.value = SyncStatus("Connecting…", busy = true)
            try {
                val normalized = MemosClient.normalizedServer(server, allowLoopbackForTests).toASCIIString()
                val user = MemosClient(normalized, token, allowLoopbackForTests = allowLoopbackForTests).authenticate()
                val config = AccountConfiguration(normalized, user,
                    MemosClient.accountNamespace(MemosClient.normalizedServer(normalized, allowLoopbackForTests), user))
                syncJob?.cancel(); syncJob?.join(); wakeJob?.cancel()
                val notes = graph.repository.value.forAccount(config.namespace)
                // Only the never-configured local namespace is claimable, and the claim is transactional.
                accounts.save(AccountCredentials(config, token))
                notes.importLocalDrafts()
                notes.clearTransientErrors()
                graph.repository.value = notes
                currentToken = token
                currentServerUri = java.net.URI.create(normalized)
                activeApi = MemosClient(normalized, token, user, allowLoopbackForTests)
                engine = SyncEngine(notes, requireNotNull(activeApi))
                notes.setMetadata("authenticationPaused", "false")
                notes.setMetadata("retryAt", "")
                notes.retry()
                settingsFlow.value = ConnectionSettings(normalized, user.removePrefix("users/"), connected = true)
                statusFlow.value = SyncStatus("Connected. Saved on this device")
                registerBackgroundWork()
                trigger()
            } catch (error: CancellationException) { throw error }
            catch (error: Exception) {
                statusFlow.value = SyncStatus(error.message ?: "Connection failed. Saved notes remain on this device.",
                    needsAuthentication = error is MemosApiException && error.needsAuthentication)
                throw error
            }
        }
    }

    override suspend fun retry() { sync(force = true) }

    override suspend fun sync(force: Boolean): Boolean = request(force) == Outcome.SYNCED

    suspend fun runBackground(): Boolean {
        val result = request(false)
        if (result == Outcome.SYNCED) {
            try { graph.refreshWidgets?.invoke() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { android.util.Log.w("MemoizeSync", "Widget refresh failed") }
        }
        return result != Outcome.RETRY
    }

    private suspend fun request(force: Boolean): Outcome = withContext(Dispatchers.Main.immediate) {
        ready.await()
        if (engine == null) return@withContext Outcome.BLOCKED
        val running = syncJob?.takeIf { it.isActive }
        if (running == null || force) trigger(force)
        syncJob?.await() ?: Outcome.BLOCKED
    }

    private fun trigger(force: Boolean = false) {
        if (engine == null) return
        forceRequested = forceRequested || force
        if (syncJob?.isActive == true) { repeatSync = true; return }
        wakeJob?.cancel()
        syncJob = graph.scope.async {
            var outcome = Outcome.BLOCKED
            do {
                repeatSync = false
                val active = engine ?: break
                val requested = forceRequested
                forceRequested = false
                outcome = synchronize(active, requested)
            } while (forceRequested || (repeatSync && outcome == Outcome.SYNCED))
            outcome
        }
    }

    private suspend fun synchronize(active: SyncEngine, force: Boolean): Outcome = activation.withLock {
        if (active !== engine) return@withLock Outcome.BLOCKED
        val notes = graph.repository.value
        val now = System.currentTimeMillis()
        val deferred = (notes.metadata("serverRetryAt")?.toLongOrNull() ?: 0) > now ||
            (!force && (notes.metadata("retryAt")?.toLongOrNull() ?: 0) > now)
        var passFailed = false
        val outcome = try {
            if (!deferred) {
                statusFlow.value = SyncStatus("Syncing…", busy = true)
                active.synchronizeOnce(force)
            }
            val paused = notes.metadata("authenticationPaused") == "true"
            val pending = notes.pending()
            val cleanup = notes.attachmentCleanup()
            val failures = pending.count { it.error != null && it.retryAt == Long.MAX_VALUE } +
                cleanup.count { it.error != null && it.retryAt == Long.MAX_VALUE }
            val waiting = deferred || pending.any { it.error != null && it.retryAt != Long.MAX_VALUE } ||
                cleanup.any { it.error != null && it.retryAt != Long.MAX_VALUE }
            statusFlow.value = when {
                paused -> SyncStatus("Reconnect in Settings to sync. Notes are saved locally.", needsAuthentication = true)
                failures > 0 -> SyncStatus("$failures ${if (failures == 1) "item needs" else "items need"} attention")
                waiting -> SyncStatus("Saved locally. Sync will retry automatically.", offline = true)
                pending.isNotEmpty() || cleanup.isNotEmpty() -> SyncStatus("Waiting to sync")
                else -> SyncStatus("Up to date")
            }
            when {
                paused -> Outcome.BLOCKED
                waiting -> Outcome.RETRY
                failures > 0 -> Outcome.BLOCKED
                else -> Outcome.SYNCED
            }
        } catch (error: CancellationException) { throw error }
        catch (error: Exception) {
            passFailed = true
            val api = error as? MemosApiException
            val retry = api == null || api.retryable
            val category = api?.let { "HTTP ${it.status}" } ?: error.javaClass.simpleName
            android.util.Log.i("MemoizeSync", "Sync interrupted ($category), retry=$retry")
            statusFlow.value = when {
                api?.needsAuthentication == true -> SyncStatus("Reconnect in Settings to sync.", needsAuthentication = true)
                retry -> SyncStatus("Saved locally. Sync will retry automatically ($category).", offline = true)
                else -> SyncStatus(error.message ?: "Server rejected sync ($category)")
            }
            if (retry) Outcome.RETRY else Outcome.BLOCKED
        }
        val wake = active.nextWake()
        wakeJob?.cancel()
        if (wake != null && (!passFailed || outcome != Outcome.BLOCKED)) {
            val wait = maxOf(if (outcome == Outcome.SYNCED) 0L else 2_000L, wake - System.currentTimeMillis())
            wakeJob = graph.scope.launch { delay(wait); trigger() }
            scheduleBackgroundWork(wait)
        }
        outcome
    }

    private fun registerBackgroundWork() {
        val periodic = PeriodicWorkRequestBuilder<MemoizeSyncWorker>(15, TimeUnit.MINUTES)
            .setConstraints(connectivity()).build()
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(PERIODIC_WORK, ExistingPeriodicWorkPolicy.UPDATE, periodic)
        scheduleBackgroundWork(0)
    }

    private fun scheduleBackgroundWork(delayMillis: Long) {
        val request = OneTimeWorkRequestBuilder<MemoizeSyncWorker>().setConstraints(connectivity())
            .setInitialDelay(delayMillis, TimeUnit.MILLISECONDS).build()
        WorkManager.getInstance(context).enqueueUniqueWork(PENDING_WORK, ExistingWorkPolicy.KEEP, request)
    }

    private fun connectivity(): Constraints = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

    companion object {
        private const val PERIODIC_WORK = "memoize-periodic-sync"
        private const val PENDING_WORK = "memoize-pending-sync"
    }
}
