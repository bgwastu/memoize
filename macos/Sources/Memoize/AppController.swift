import AppKit
import KeyboardShortcuts
import CryptoKit
import Network
import UniformTypeIdentifiers
import MemoizeCore
import Sparkle

@MainActor final class AppController: NSObject, NSApplicationDelegate {
    private(set) var editor: NoteEditor!
    private(set) var library: NotesSidebar!
    private let settings = SettingsWindow()
    private let captureMonitor = ScreenCaptureMonitor()
    private let presence = AppPresence()
    private var loginLaunch = false
    private var store: LocalStore?
    private var sync: SyncEngine?
    private var client: MemosClient?
    private var current: Note?
    /// The note opened with New note, from creation until the user leaves it.
    /// Every exit goes through `leaveDraft`, so a cleared draft is handled in one place.
    private struct Draft {
        var id: String
        /// The note Back returns to.
        var returnID: String?
        /// The store has a copy, so leaving it blank must delete that copy.
        var saved = false
        /// The editor is blank: nothing is saved, and any stored copy is stale.
        var blank = true
        /// Attachments of discarded captures that native Undo may bring back.
        var attachments: [String:RemoteAttachment] = [:]
    }
    private var draft: Draft?
    private var temporary: Bool { draft?.blank == true }
    /// Notes being discarded; an in-flight refresh must not list them again.
    private var discarding = Set<String>()
    private var navigationID: String?
    private var all: [NoteSummary] = []
    private var cache: [String:Note] = [:]
    private var hasUnsavedText = false
    private var editGeneration = 0
    private var openGeneration = 0
    private var refreshGeneration = 0
    private var firstUnsaved: Date?
    private var autosave: Task<Void,Never>?
    private var saveQueue: Task<Void,Never>?
    private var knownTags: [String] = []
    private var searchTask: Task<Void,Never>?
    private var deletionAlert: NSAlert?
    private var deleting = Set<String>()
    private struct BriefNotice {
        let id = UUID()
        let message: String
        let undo: NoticeUndo?
        let noteID: String?
    }
    private enum NoticeUndo {
        case deletion(String,LocalStore)
        case attachment(AttachmentRemoval)
    }
    private final class AttachmentRemoval {
        var noteID: String
        var wasDraft: Bool
        let file: AttachedFile
        let store: LocalStore
        var restoration: ReferenceRestoration
        init(noteID: String, wasDraft: Bool, file: AttachedFile, store: LocalStore, restoration: ReferenceRestoration) {
            self.noteID = noteID; self.wasDraft = wasDraft; self.file = file; self.store = store; self.restoration = restoration
        }
    }
    private var attachmentUndo: AttachmentRemoval? {
        if case .attachment(let removal) = briefNotice?.undo { return removal }; return nil
    }
    private var briefNotice: BriefNotice?
    private var removingAttachment = false
    private var noticeTimer: Task<Void,Never>?
    private var noticeUndoTask: Task<Void,Never>?
    private var statusText = "Saved on this Mac"
    private var syncState: SyncIndicator.State = .local
    private var hasPendingSync = false
    private var backgroundSyncError: String?
    private var observers: [any NSObjectProtocol] = []
    private var attachmentWrites: [UUID:Task<Void,Never>] = [:]
    private var attachmentCounts: [String:Int] = [:]
    private let network = NWPathMonitor()
    private var shuttingDown = false
    private var readyToQuit = false
    private var loadingCredentials = false
    private var diskError: String?
    private var unsavedRecovery: [String:Note] = [:]
    private var updater: SPUStandardUpdaterController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults:["showDock":true,"showMenuBar":true,"pinned":true])
        AppAppearance.saved.apply()
        // The launch Apple event is only available during synchronous startup.
        let event = NSAppleEventManager.shared().currentAppleEvent
        loginLaunch = event?.paramDescriptor(forKeyword:keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || event?.paramDescriptor(forKeyword:keyAELaunchedAsLogInItem) != nil
        #if !DEBUG
        if !ProcessInfo.processInfo.arguments.contains("--connect-stdin") {
            updater = SPUStandardUpdaterController(startingUpdater:true,updaterDelegate:nil,userDriverDelegate:nil)
            settings.model.updater = updater?.updater
        }
        #endif
        editor = NoteEditor(); library = NotesSidebar(editor:editor); installMenus(); connectUI()
        KeyboardShortcuts.onKeyUp(for:.toggleNote) { [weak self] in self?.toggleNote() }
        KeyboardShortcuts.onKeyUp(for:.toggleLibrary) { [weak self] in self?.toggleLibrary() }
        network.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied { Task { @MainActor in await self?.sync?.schedule(after:0.5) } }
        }
        network.start(queue:DispatchQueue(label:"net.wastu.memoize.network",qos:.utility))
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName:NSWorkspace.willSleepNotification,object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in await self?.finishAttachmentWrites(); self?.flush(); await self?.saveQueue?.value; await self?.sync?.stop() }
        })
        observers.append(center.addObserver(forName:NSWorkspace.didWakeNotification,object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in
                if let sync = self?.sync { await sync.start() } else { await self?.resumeConnection() }
            }
        })
        Task { await launch() }
    }
    private var support: URL {
        if let path = ProcessInfo.processInfo.environment["MEMOIZE_DATA_DIR"] { return URL(fileURLWithPath:path,isDirectory:true) }
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appending(path:"Memoize",directoryHint:.isDirectory)
    }
    private func launch() async {
        do {
            if ProcessInfo.processInfo.arguments.contains("--connect-stdin") { try await connectFromInput(); return }
            let namespace = UserDefaults.standard.string(forKey:"namespace") ?? "local"
            try await openStore(namespace:namespace)
            let presentationReady = ProcessInfo.processInfo.arguments.contains("--presentation-ready")
            let showNote = NotePresentation.launch(atLogin:loginLaunch, background:presentationReady) == .editor
            if let id = try await store?.metadata("selected"), all.contains(where:{ $0.id == id }) { openNote(id,show:showNote) }
            else if let id = all.first?.id { openNote(id,show:showNote) }
            else { newNote(show:showNote,notify:false) }
            await resumeConnection()
            if showNote, UserDefaults.standard.string(forKey:"namespace") == nil { settings.show() }
        } catch {
            showError(error)
            if ProcessInfo.processInfo.arguments.contains("--connect-stdin") {
                FileHandle.standardError.write(Data(("Connection failed: " + error.localizedDescription + "\n").utf8)); exit(1)
            }
        }
    }
    private func openStore(namespace: String) async throws {
        let directory = support.appending(path:namespace,directoryHint:.isDirectory)
        let newStore = try await Task.detached(priority:.userInitiated) { try LocalStore(directory:directory) }.value
        clearNotice(); syncState = .local; statusText = "Saved on this Mac"
        store = newStore; cache = [:]; current = nil; navigationID = nil; draft = nil
        try await refresh()
    }
    private func connectUI() {
        editor.onEdit = { [weak self] text in self?.edited(text) }
        editor.onTextReplacement = { [weak self] id,range,length in
            guard let removal = self?.attachmentUndo, removal.noteID == id else { return }
            removal.restoration.applyEdit(range,replacementLength:length)
        }
        editor.toast.onUndo = { [weak self] in self?.undoNotice() }
        editor.onPosition = { [weak self] in self?.rememberPosition() }
        editor.onHide = { [weak self] in self?.hideEditor() }
        editor.onNew = { [weak self] in self?.newNote() }
        editor.onLibrary = { [weak self] in self?.toggleLibrary() }
        editor.onDelete = { [weak self] in self?.deleteNote() }
        editor.textView.onEmptyBackspace = { [weak self] in
            guard let self else { return false }
            // Backspace in an empty new note stays there. Leaving is what deletes it.
            if let id = self.draft?.id, id == self.current?.id { return false }
            self.deleteNote()
            return true
        }
        editor.onPin = { [weak self] in self?.setPinnedWindows($0) }
        setPinnedWindows(editor.panel.level == .floating)
        editor.onTag = { [weak self] in self?.library.filter($0) }
        editor.onReferences = { [weak self] in self?.updateAttachments($0) }
        editor.textView.globalSearch = { [weak self] in self?.library.show(searching:true) }
        editor.textView.onImage = { [weak self] data,name,mime in self?.insertAttachment(data,name:name,mime:mime) }
        editor.textView.onFile = { [weak self] url in
            self?.insertAttachment(file:url,name:url.lastPathComponent,mime:UTType(filenameExtension:url.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
        }
        editor.attachmentStrip.onPreview = { [weak self] file,anchor in
            guard let self, let store, let noteID = current?.id else { return }
            let key = SHA256.hash(data:Data(file.id.utf8)).map { String(format:"%02x",$0) }.joined()
            Task {
                do {
                    let url = try await Task.detached(priority:.userInitiated) {
                        try AttachmentFiles.previewURL(file.url,filename:file.name,directory:store.directory.appending(path:"Previews/" + key,directoryHint:.isDirectory))
                    }.value
                    guard current?.id == noteID else { return }
                    editor.showAttachment(at:url,anchor:anchor)
                } catch { showError(error) }
            }
        }
        editor.attachmentStrip.onRemove = { [weak self] in self?.removeAttachment($0) }
        editor.attachmentStrip.onDownload = { [weak self] in self?.downloadAttachment($0) }
        library.onSelect = { [weak self] id in
            guard let self else { return }
            if library.overlay { library.hide() }
            openNote(id,find:library.search.stringValue.isEmpty ? nil : library.search.stringValue)
        }
        editor.textView.closeSidebar = { [weak self] in
            guard let self, library.isVisible else { return false }
            library.hide()
            return true
        }
        editor.onCollapse = { [weak self] in self?.library.hide() }
        library.onNew = { [weak self] in self?.library.hide(); self?.newNote() }
        library.onShow = { [weak self] in
            guard let self, !editor.panel.isVisible || editor.panel.isMiniaturized || NSApp.isHidden else { return }
            editor.show()
        }
        library.onVisibilityChange = { [weak self] in self?.editor.setLibraryVisible($0) }
        editor.setLibraryVisible(false)
        library.onSettings = { [weak self] in self?.settings.show() }
        library.onSearch = { [weak self] _,_ in self?.scheduleSearch() }
        settings.model.connect = { [weak self] server,token in try await self?.configure(server:server,token:token) }
        settings.model.onPresenceChange = { [weak self] in
            guard let self else { return }
            presence.apply(settings.model)
        }
        settings.model.onScreenSharePrivacyChange = { [weak self] _ in self?.applyNativePrivacy() }
        captureMonitor.onChange = { [weak self] captured in
            self?.editor.updateNativeCapturePrivacy(NativeWindowPrivacy.isEnabled,captured:captured)
        }
        applyNativePrivacy()
    }
    private func setPinnedWindows(_ pinned: Bool) {
        settings.pinned = pinned
    }
    private func configure(server value: String, token replacement: String) async throws {
        await finishAttachmentWrites()
        flush(); await saveQueue?.value
        if let diskError { throw MemoizeError.message(diskError) }
        let server = try MemosClient.normalizedServer(value)
        let oldUser = UserDefaults.standard.string(forKey:"user") ?? ""
        let account = Credentials.namespace(server:server,user:oldUser)
        let token: String
        if replacement.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            guard let saved = try await Task.detached(operation:{ try Credentials.read(account:account) }).value else { throw MemoizeError.message("Enter a Memos access token.") }; token = saved
        } else { token = replacement.trimmingCharacters(in:.whitespacesAndNewlines) }
        let connection = MemosClient(server:server,token:token)
        let user = try await connection.authenticate()
        let namespace = Credentials.namespace(server:server,user:user)
        try await Task.detached { try Credentials.save(token,account:namespace) }.value
        await sync?.stop()
        try await openStore(namespace:namespace)
        UserDefaults.standard.set(server.absoluteString,forKey:"server"); UserDefaults.standard.set(user,forKey:"user"); UserDefaults.standard.set(namespace,forKey:"namespace")
        await startSync(server:server,user:user,token:token)
        if let id = all.first?.id { openNote(id) } else { newNote() }
    }
    private func startSync(server: URL, user: String, token: String) async {
        guard let store else { return }
        let client = MemosClient(server:server,token:token,user:user); self.client = client
        let worker = SyncEngine(store:store,api:client) { [weak self] event in await self?.syncEvent(event) }
        sync = worker; await worker.start()
    }
    private func resumeConnection() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains("--connect-stdin"),
              sync == nil, !loadingCredentials, let currentStore = store,
              let raw = UserDefaults.standard.string(forKey:"server"),
              let user = UserDefaults.standard.string(forKey:"user"),
              let server = try? MemosClient.normalizedServer(raw) else { return }
        loadingCredentials = true; defer { loadingCredentials = false }
        do {
            let token = try await Task.detached { try Credentials.read(account:Credentials.namespace(server:server,user:user)) }.value
            guard store === currentStore, sync == nil else { return }
            if let token { await startSync(server:server,user:user,token:token) }
            else { showError(MemoizeError.message("Reconnect in Settings to resume sync.")) }
        } catch {
            guard store === currentStore else { return }
            showError(error)
            FileHandle.standardError.write(Data(("Memoize credential access: " + error.localizedDescription + "\n").utf8))
        }
    }
    private func syncEvent(_ event: SyncEvent) async {
        switch event {
        case .working: statusText = "Syncing…"; syncState = .working
        case .idle: statusText = "All changes synced"; syncState = .synced
        case .offline(let error): statusText = "Offline: " + error; syncState = .offline
        case .failed(let error): statusText = error; syncState = .failed
        case .conflict: statusText = "Both versions kept"; syncState = .conflict
        case .changed: break
        }
        if case .changed = event {
            do {
                // Wait for every queued autosave, including ones enqueued while waiting.
                // Reading the store mid-save would return text older than the editor.
                var settled = saveQueue
                while let queue = settled { await queue.value; settled = saveQueue == queue ? nil : saveQueue }
                let generation = editGeneration, queue = saveQueue
                cache = cache.filter { $0.key == current?.id || unsavedRecovery[$0.key] != nil }
                try await refresh()
                if let current, let fresh = try await store?.note(current.id), self.current?.id == fresh.id,
                   generation == editGeneration, saveQueue == queue, !hasUnsavedText, !editor.textView.hasMarkedText(),
                   // A cleared capture is still saved with its old text; merging would bring it back.
                   !temporary {
                    if fresh.deleted || fresh.deleteAfter != nil { if let id = all.first?.id { openNote(id,show:false) } else { newNote(show:false) } }
                    else {
                        self.current = fresh; cache[fresh.id] = fresh
                        // Replace only the changed span; typing position and Undo history stay valid.
                        editor.merge(fresh)
                        rememberPosition()
                        let content = fresh.content
                        let references = await Task.detached { MarkdownAnalysis.parse(content) }.value
                        if self.current?.id == fresh.id, sameSource(editor.textView.source,content) { updateAttachments(references) }
                    }
                }
            } catch { showError(error) }
        }
        showStatus()
    }
    private func showStatus() {
        if let diskError { editor.syncIndicator.set(.failed,detail:"Save failed: " + diskError) }
        else if let error = current?.error ?? backgroundSyncError { editor.syncIndicator.set(.failed,detail:error) }
        else if syncState == .offline || syncState == .failed || syncState == .working || syncState == .conflict { editor.syncIndicator.set(syncState,detail:statusText) }
        else if hasUnsavedText { editor.syncIndicator.set(.pending,detail:"Saving on this Mac…") }
        else if hasPendingSync || (!temporary && current?.dirty == true) { editor.syncIndicator.set(.pending,detail:"Saved on this Mac. Waiting to sync.") }
        else { editor.syncIndicator.set(syncState,detail:statusText) }
        library.status.stringValue = ["Saved on this Mac","All changes synced","Syncing…"].contains(statusText) ? "" : statusText
        editor.setLastUpdated(temporary ? nil : current?.modified)
    }
    private func edited(_ text: String) {
        guard var note = current else { return }
        if let removal = attachmentUndo, removal.noteID == note.id { removal.restoration.source = text }
        let empty = text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        // Stay on this note while it is empty. Deletion waits until the user leaves.
        if empty, draft?.id == note.id {
            note.content = text; current = note; cache[note.id] = note; draft?.blank = true
            autosave?.cancel(); autosave = nil; editGeneration += 1; hasUnsavedText = false; firstUnsaved = nil
            showStatus(); return
        }
        if temporary, !empty, let restored = draft?.attachments {
            if draft?.saved != true { note.created = Date() }
            note.modified = Date(); draft?.blank = false; draft?.saved = true
            // Native Undo can restore an attachment after a cleared capture received
            // a fresh identity. Its cached bytes must follow the restored source.
            note.attachments += restored.values.filter { image in
                text.contains("/file/" + image.name) && !note.attachments.contains(where:{ $0.name == image.name })
            }
        } else if !temporary, !sameSource(note.content,text) {
            note.modified = Date()
        }
        note.content = text; current = note; cache[note.id] = note
        editGeneration += 1
        guard !temporary else { hasUnsavedText = false; showStatus(); return }
        hasUnsavedText = true
        if firstUnsaved == nil { firstUnsaved = Date() }
        autosave?.cancel()
        let delay = min(0.15,max(0,0.5 - Date().timeIntervalSince(firstUnsaved!)))
        autosave = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(delay)) } catch { return }
            self?.flush()
        }
        Task { await sync?.schedule(after:1.2) }; showStatus()
    }
    private func discardEmptyNewNote(_ discarded: Note, content: String) {
        let notify = !removingAttachment
        var restorable = draft?.attachments ?? [:]
        for image in discarded.attachments { restorable[image.name] = image }
        autosave?.cancel(); autosave = nil; positionTask?.cancel()
        editGeneration += 1; openGeneration += 1; hasUnsavedText = false; firstUnsaved = nil
        var blank = Note(); blank.content = content
        if let removal = attachmentUndo, removal.noteID == discarded.id { removal.noteID = blank.id; removal.wasDraft = true }
        current = blank; navigationID = blank.id
        draft = Draft(id:blank.id,returnID:draft?.returnID,attachments:restorable)
        cache.removeValue(forKey:discarded.id); all.removeAll { $0.id == discarded.id }; discarding.insert(discarded.id)
        editor.continueDraft(as:blank.id)
        showStatus()
        guard let store else { return }
        let previous = saveQueue
        saveQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                // Queue behind earlier autosaves so they cannot resurrect the discarded note.
                if try await store.note(discarded.id) != nil {
                    try await store.markDelete(discarded.id,undoInterval:0)
                    showDeletionNotice(notify:notify)
                } else {
                    if notify { showBriefNotice("Note deleted") }
                }
                unsavedRecovery.removeValue(forKey:discarded.id)
                if unsavedRecovery.isEmpty { diskError = nil }
                discarding.remove(discarded.id)
                try await refresh()
            } catch {
                discarding.remove(discarded.id)
                unsavedRecovery[discarded.id] = discarded; diskError = error.localizedDescription; showStatus()
            }
        }
    }
    /// Enqueue an immutable snapshot; switching notes never waits on disk or parsing.
    private func flush() {
        autosave?.cancel(); autosave = nil
        guard let store, var note = current else { return }
        // The visible source is authoritative, including native undo/redo at an event boundary.
        let visible = editor.textView.source
        if !sameSource(note.content,visible) { edited(visible); flush(); return }
        guard !temporary else { return }
        guard hasUnsavedText else { return }
        if draft?.id == note.id, note.content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            hasUnsavedText = false; firstUnsaved = nil; return
        }
        let selection = editor.textView.selectedRange(); note.cursor = selection.location; note.selectionLength = selection.length; note.scroll = editor.scrollView.contentView.bounds.origin.y
        current = note; cache[note.id] = note
        let snapshot = note; let generation = editGeneration; let previous = saveQueue
        hasUnsavedText = false; firstUnsaved = nil
        let parsed = editor.cachedAnalysis(for:snapshot.content)
        saveQueue = Task { [weak self] in
            await previous?.value
            do {
                let tags = await Task.detached(priority:.userInitiated) { (parsed ?? MarkdownAnalysis.parse(snapshot.content)).tagValues }.value
                let saved = try await store.saveEdit(snapshot,content:snapshot.content,tags:tags,cursor:snapshot.cursor,selectionLength:snapshot.selectionLength,scroll:snapshot.scroll)
                guard let self else { return }
                unsavedRecovery.removeValue(forKey:snapshot.id)
                if unsavedRecovery.isEmpty { diskError = nil }
                if editGeneration == generation && current?.id == snapshot.id { current = saved; cache[snapshot.id] = saved }
                try await refresh()
                await sync?.schedule(after:1)
                showStatus()
            } catch {
                guard let self else { return }
                diskError = error.localizedDescription
                // Retain the exact buffer and offer an export instead of claiming it was saved.
                cache[snapshot.id] = snapshot
                unsavedRecovery[snapshot.id] = snapshot
                if current?.id == snapshot.id { hasUnsavedText = true }
                showStatus()
            }
        }
    }
    private func rememberPosition(immediate: Bool = false) {
        guard let store, var note = current else { return }
        let selection = editor.textView.selectedRange(); note.cursor = selection.location; note.selectionLength = selection.length; note.scroll = editor.scrollView.contentView.bounds.origin.y
        current = note; cache[note.id] = note
        guard !temporary else { return }
        // Positions are cheap metadata; debounce selection movement independently of typing.
        positionTask?.cancel()
        positionTask = Task {
            do {
                if !immediate { try await Task.sleep(for:.milliseconds(250)) }
                try await store.savePosition(id:note.id,cursor:note.cursor,length:note.selectionLength,scroll:note.scroll)
            } catch { }
        }
    }
    private var positionTask: Task<Void,Never>?
    private func openNote(_ id: String, show: Bool = true, find query: String? = nil, direction: Int = 0) {
        if current?.id == id {
            openGeneration += 1; navigationID = id
            if show { editor.show() }; if let query { editor.find(query:query) }; return
        }
        rememberPosition(immediate:true); flush(); openGeneration += 1; let generation = openGeneration
        navigationID = id
        if let note = unsavedRecovery[id] ?? cache[id] {
            install(note,show:show,direction:direction); if let query { editor.find(query:query) }
        }
        else {
            Task {
                do {
                    guard let note = try await store?.note(id), generation == openGeneration else { return }
                    // The old editor stays usable during a cache miss. Capture
                    // input that arrived while the database read was suspended.
                    rememberPosition(immediate:true); flush()
                    guard generation == openGeneration else { return }
                    install(note,show:show,direction:direction)
                    if let query { editor.find(query:query) }
                } catch { showError(error) }
            }
        }
    }
    private func install(_ note: Note, show: Bool, direction: Int = 0, draft newDraft: Draft? = nil) {
        // The editor still shows the outgoing note here, so a cleared draft is judged on what the user left.
        if draft != nil, draft?.id != note.id { leaveDraft() }
        if let newDraft { draft = newDraft }
        openGeneration += 1; navigationID = note.id
        if briefNotice?.message == "New note", briefNotice?.noteID != note.id { clearNotice() }
        current = note; cache[note.id] = note; hasUnsavedText = false; firstUnsaved = nil
        editor.display(note,direction:direction); if show { editor.show() }; showStatus()
        Task { try? await store?.setMetadata("selected",value:note.id) }
        if let index = all.firstIndex(where:{ $0.id == note.id }) {
            let ids = all[max(0,index - 2)...min(all.count - 1,index + 2)].map(\.id)
            Task {
                for id in ids where cache[id] == nil { if let item = try? await store?.note(id) { cache[id] = item } }
                if cache.count > 12 { cache = cache.filter { ids.contains($0.key) || $0.key == current?.id } }
            }
        }
    }
    private func newNote(show: Bool = true, notify: Bool = true, direction: Int = 0) {
        if temporary { if show { editor.show() }; if show && notify { showNewNoteNotice() }; return }
        rememberPosition(immediate:true); flush(); openGeneration += 1
        let note = Note(); navigationID = note.id
        install(note,show:show,direction:direction,draft:Draft(id:note.id,returnID:current?.id))
        if show && notify { showNewNoteNotice() }
    }
    private func showNewNoteNotice() {
        showBriefNotice("New note")
    }
    private func showBriefNotice(_ text: String, undo: NoticeUndo? = nil, until deadline: Date? = nil) {
        noticeTimer?.cancel()
        let notice = BriefNotice(message:text,undo:undo,noteID:current?.id); briefNotice = notice
        editor.showToast(text,canUndo:undo != nil)
        let duration = deadline?.timeIntervalSinceNow ?? (undo == nil ? 1.6 : 5)
        noticeTimer = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(max(0,duration))) } catch { return }
            guard self?.briefNotice?.id == notice.id else { return }; self?.clearNotice()
        }
    }
    private func clearNotice() {
        noticeTimer?.cancel(); noticeTimer = nil; briefNotice = nil; editor?.showToast(nil)
    }
    private func undoNotice() {
        guard let undo = briefNotice?.undo else { return }
        clearNotice()
        let previous = noticeUndoTask
        noticeUndoTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                switch undo {
                case .deletion(let id,let originalStore):
                    guard store === originalStore else { return }
                    guard try await originalStore.undoDelete(id) else { throw MemoizeError.message("The Undo period has ended.") }
                    guard let restored = try await originalStore.note(id), store === originalStore else { return }
                    cache[id] = restored; try await refresh()
                    guard store === originalStore else { return }; openNote(id)
                    showBriefNotice("Note restored")
                    await sync?.schedule(after:0)
                case .attachment(let removal):
                    try await restoreAttachment(removal)
                    guard store === removal.store else { return }
                    showBriefNotice("Attachment restored")
                }
            } catch { showError(error); showBriefNotice("Couldn’t restore the item") }
        }
    }
    private func navigate(_ direction: Int) {
        // Read the actual editor before choosing a destination. A final delete/undo can
        // share an AppKit event boundary with the navigation shortcut.
        flush()
        if let draft, current?.id == draft.id, direction > 0 || draft.blank {
            // Back from a new note returns where New note was chosen, whether or not
            // the note has reached the list yet. A blank one has nothing newer.
            guard direction > 0 else { return }
            let back = draft.returnID.flatMap { id in all.contains(where:{ $0.id == id }) ? id : nil } ?? all.first { $0.id != draft.id }?.id
            if let back { openNote(back,direction:direction) }
            return
        }
        guard let id = navigationID, let index = all.firstIndex(where:{ $0.id == id }) else {
            if direction > 0, let first = all.first?.id { openNote(first,direction:direction) } else if direction < 0 { newNote(direction:direction) }; return
        }
        let target = index + direction
        if target < 0 { newNote(direction:direction) }
        else if all.indices.contains(target) { openNote(all[target].id,direction:direction) }
    }
    private func refresh() async throws {
        guard let store else { return }
        refreshGeneration += 1; let generation = refreshGeneration
        let query = library.search.stringValue; let tag = library.selectedTag
        async let summaries = store.summaries()
        async let tags = store.tags()
        async let pending = store.hasPendingSync()
        let (allNotes,tagValues,pendingSync) = try await (summaries,tags,pending)
        guard generation == refreshGeneration else { return }
        all = allNotes.filter { !discarding.contains($0.id) }
        knownTags = tagValues
        hasPendingSync = pendingSync; backgroundSyncError = allNotes.first(where:{ $0.error != nil })?.error
        showStatus()
        guard sameSource(query,library.search.stringValue), tag == library.selectedTag else { return }
        try await updateResults(store,query:query,tag:tag)
    }

    private func updateResults(_ source: LocalStore, query: String, tag: String?) async throws {
        let matches = query.isEmpty && tag == nil ? all : try await source.summaries(query:query,tag:tag)
        guard !Task.isCancelled, store === source, sameSource(query,library.search.stringValue),
              tag.map({ Data($0.utf8) }) == library.selectedTag.map({ Data($0.utf8) }) else { return }
        library.update(matches.filter { !discarding.contains($0.id) },tagValues:knownTags,selected:current?.id,query:query)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        guard let store else { return }
        let query = library.search.stringValue, tag = library.selectedTag
        searchTask = Task {
            do {
                if !query.isEmpty { try await Task.sleep(for:.milliseconds(45)) }
                try await updateResults(store,query:query,tag:tag)
            } catch is CancellationError { } catch { if !Task.isCancelled { library.status.stringValue = error.localizedDescription } }
        }
    }
    private func deleteNote() {
        guard store != nil, deletionAlert == nil else { return }
        flush()
        guard let note = current, !deleting.contains(note.id) else { return }
        if editor.textView.string.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, note.attachments.isEmpty {
            if temporary {
                // Leaving a saved draft deletes it with Undo; an unsaved one has nothing to undo.
                let saved = draft?.id == note.id && draft?.saved == true
                leaveDeletedNote(note.id)
                if !saved { showDeletionNotice() }
            } else { commitDeletion(note.id) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Delete this note?"
        alert.informativeText = "It will also be deleted from Memos when synced."
        alert.addButton(withTitle:"Cancel")
        alert.addButton(withTitle:"Delete").hasDestructiveAction = true
        deletionAlert = alert
        editor.show()
        alert.beginSheetModal(for:editor.panel) { [weak self] response in
            guard let self else { return }
            deletionAlert = nil
            if response == .alertSecondButtonReturn { commitDeletion(note.id) }
        }
    }
    private func commitDeletion(_ id: String) {
        guard let store, deleting.insert(id).inserted else { return }
        let previous = saveQueue
        saveQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { deleting.remove(id) }
            do {
                let now = Date(); let deadline = now.addingTimeInterval(5)
                try await store.markDelete(id,now:now,undoInterval:5)
                cache.removeValue(forKey:id); unsavedRecovery.removeValue(forKey:id)
                leaveDeletedNote(id)
                try await refresh()
                showBriefNotice("Note deleted",undo:.deletion(id,store),until:deadline)
                await sync?.schedule(after:0)
            } catch { showError(error) }
        }
    }
    private func leaveDeletedNote(_ id: String) {
        let index = all.firstIndex(where:{ $0.id == id })
        let adjacent = index.flatMap { i in all.indices.contains(i + 1) ? all[i + 1].id : (i > 0 ? all[i - 1].id : nil) }
        all.removeAll { $0.id == id }; cache.removeValue(forKey:id)
        guard current?.id == id else { return }
        let destination = adjacent ?? draft?.returnID.flatMap { id in all.contains(where:{ $0.id == id }) ? id : nil } ?? all.first?.id
        hasUnsavedText = false; autosave?.cancel(); positionTask?.cancel()
        if let destination { openNote(destination,direction:1) }
        else { leaveDraft(); current = nil; newNote(notify:false) }
    }
    /// Ends the new-note session. A draft that was saved and is now blank is deleted;
    /// one with content simply becomes an ordinary note.
    private func leaveDraft(undoable: Bool = true) {
        guard let left = draft else { return }
        draft = nil
        let blank = editor.textView.string.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        if left.saved, blank, current?.id == left.id, !deleting.contains(left.id) { deleteAbandonedNewNote(left.id,undoable:undoable) }
    }
    /// Queue the delete behind any save of the note's last real text.
    private func deleteAbandonedNewNote(_ id: String, undoable: Bool = true) {
        let discarded = cache[id] ?? (current?.id == id ? current : nil)
        cache.removeValue(forKey:id); all.removeAll { $0.id == id }
        guard let store else { return }
        discarding.insert(id)
        let previous = saveQueue
        saveQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                if try await store.note(id) != nil {
                    let now = Date(), interval: TimeInterval = undoable ? 5 : 0
                    try await store.markDelete(id,now:now,undoInterval:interval)
                    if undoable { showBriefNotice("Note deleted",undo:.deletion(id,store),until:now.addingTimeInterval(interval)) }
                    await sync?.schedule(after:0)
                }
                unsavedRecovery.removeValue(forKey:id)
                if unsavedRecovery.isEmpty { diskError = nil }
                discarding.remove(id)
                try await refresh()
            } catch {
                discarding.remove(id)
                if let discarded { unsavedRecovery[id] = discarded }
                diskError = error.localizedDescription; showStatus()
            }
        }
    }
    private func showDeletionNotice(notify: Bool = true) {
        if notify { showBriefNotice("Note deleted") }
        Task { await sync?.schedule(after:0) }
    }
    private func insertAttachment(_ data: Data? = nil, file: URL? = nil, name: String, mime: String, target: Note? = nil) {
        guard let store, var note = target ?? current else { return }
        if let selected = current, selected.id == note.id {
            note = selected
            if temporary {
                if draft?.saved != true { note.created = Date(); note.modified = note.created }
                else { note.modified = Date() }
                draft?.saved = true; current = note
            }
            draft?.blank = false; hasUnsavedText = true; flush()
        } else if note.base == nil, note.content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            note.created = Date(); note.modified = note.created
        }
        let attachment = Attachment(id:UUID().uuidString.lowercased(),noteID:note.id,filename:name,mime:mime)
        let position = editor.textView.selectedRange()
        let job = UUID()
        attachmentCounts[note.id,default:0] += 1
        attachmentWrites[job] = Task {
            defer {
                attachmentWrites.removeValue(forKey:job)
                let remaining = (attachmentCounts[note.id] ?? 1) - 1
                attachmentCounts[note.id] = remaining > 0 ? remaining : nil
            }
            do {
                try await Task.detached(priority:.userInitiated) {
                    if let file { try AttachmentFiles.copy(file,to:store.attachmentURL(attachment.id)) }
                    else if let data { try data.write(to:store.attachmentURL(attachment.id),options:.atomic) }
                    else { throw MemoizeError.message("Missing attachment file.") }
                }.value
                await saveQueue?.value
                // A deletion that completed during import must never be resurrected.
                if let saved = try await store.note(note.id), saved.deleted || saved.deleteAfter != nil { return }
                try await store.addAttachment(attachment,to:note)
                let reference = AttachmentFiles.reference(id:attachment.id,filename:name,mime:mime)
                if current?.id == note.id {
                    // Expose the persisted attachment immediately; highlighting may
                    // finish before the subsequent text autosave reads it back.
                    current?.attachments.append(attachment.remote)
                    // Use the current selection if typing has continued, preserving native insertion/undo.
                    let selection = editor.textView.selectedRange() == position ? position : editor.textView.selectedRange()
                    let source = editor.textView.string as NSString
                    let before = selection.location > 0 && source.character(at:selection.location - 1) != 10 ? "\n" : ""
                    let after = NSMaxRange(selection) < source.length && source.character(at:NSMaxRange(selection)) != 10 ? "\n" : ""
                    editor.textView.breakUndoCoalescing()
                    let undo = editor.textView.ownUndoManager
                    // File I/O completes outside a keyboard event. With automatic
                    // grouping, the next keystroke can join this paste's open group.
                    let isolated = undo.groupingLevel == 0 && undo.groupsByEvent
                    if isolated { undo.groupsByEvent = false }
                    undo.beginUndoGrouping()
                    undo.registerUndo(withTarget:self) { controller in
                        controller.changeAttachmentAssociation(attachment,associated:false)
                    }
                    editor.textView.insertText(before + reference + after,replacementRange:selection)
                    undo.setActionName("Attach File")
                    undo.endUndoGrouping()
                    if isolated { undo.groupsByEvent = true }
                    editor.textView.breakUndoCoalescing()
                    flush(); updateAttachments(MarkdownAnalysis.parse(editor.textView.string))
                } else if let saved = try await store.note(note.id) {
                    _ = try await store.saveEdit(saved,content:saved.content + "\n" + reference,tags:saved.tags,cursor:saved.cursor,selectionLength:saved.selectionLength,scroll:saved.scroll)
                    cache.removeValue(forKey:note.id); try await refresh(); await sync?.schedule()
                }
            } catch {
                // A failed first attachment must not leave an empty captured note.
                if attachmentCounts[note.id] == 1, let selected = current, selected.id == note.id,
                   draft?.id == note.id, selected.attachments.isEmpty,
                   selected.content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    discardEmptyNewNote(selected,content:selected.content)
                    await saveQueue?.value
                }
                showError(error); showBriefNotice("Couldn’t attach " + name)
            }
        }
    }
    private func finishAttachmentWrites() async {
        while !attachmentWrites.isEmpty {
            let tasks = Array(attachmentWrites.values)
            for task in tasks { await task.value }
        }
    }
    private func changeAttachmentAssociation(_ image: Attachment, associated: Bool) {
        // AppKit may undo the attachment before reporting the text change. Keep
        // its metadata available if that text change discards the new capture.
        if !associated, draft != nil { draft?.attachments[image.remote.name] = image.remote }
        editor.textView.ownUndoManager.registerUndo(withTarget:self) { controller in
            controller.changeAttachmentAssociation(image,associated:!associated)
        }
        guard let store else { return }
        if current?.id == image.noteID {
            // Attachment-only changes invalidate older autosave snapshots too.
            editGeneration += 1
            current?.attachments.removeAll { $0.name == image.remote.name }
            if associated { current?.attachments.append(image.remote) }
            if let current { cache[current.id] = current }
        }
        let previous = saveQueue
        saveQueue = Task { [weak self] in
            await previous?.value
            do {
                try await store.setAttachmentAssociation(image,associated:associated)
                try await self?.refresh()
                await self?.sync?.schedule(after:1)
            } catch { self?.showError(error) }
        }
        flush()
    }
    private func updateAttachments(_ references: MarkdownAnalysis) {
        guard let store, let note = current else { return }
        var files: [AttachedFile] = note.attachments.map { attachment in
            let id = String(attachment.name.dropFirst("attachments/".count))
            let url = store.cachedAttachmentURL(id)
            return AttachedFile(id:attachment.name,name:attachment.filename,mime:attachment.type,url:url,available:FileManager.default.fileExists(atPath:url.path))
        }
        let server = client?.server ?? UserDefaults.standard.string(forKey:"server").flatMap { try? MemosClient.normalizedServer($0) }
        var seen = Set(note.attachments.map(\.name))
        for reference in references.images + references.links {
            let name = AttachmentFiles.referencedName(reference.destination,server:server)
            guard seen.insert(name ?? reference.destination).inserted else { continue }
            if let name {
                let url = store.cachedAttachmentURL(String(name.dropFirst(12)))
                files.append(AttachedFile(id:name,name:"Attachment",mime:"application/octet-stream",url:url,available:FileManager.default.fileExists(atPath:url.path)))
            } else if references.images.contains(reference), let url = URL(string:reference.destination,relativeTo:client?.server)?.absoluteURL, ["https","http"].contains(url.scheme ?? "") {
                let file = store.externalImageURL(url)
                files.append(AttachedFile(id:reference.destination,name:url.lastPathComponent.isEmpty ? "Image" : url.lastPathComponent,mime:UTType(filenameExtension:url.pathExtension)?.preferredMIMEType ?? "image/png",url:file,available:FileManager.default.fileExists(atPath:file.path)))
            }
        }
        editor.attachmentStrip.update(files)
    }
    private func removeAttachment(_ file: AttachedFile) {
        guard let note = current, let store else { return }
        removingAttachment = true; defer { removingAttachment = false }
        let wasDraft = draft?.id == note.id
        editor.dismissAttachmentPreview()
        let references = MarkdownAnalysis.parse(editor.textView.string)
        let server = client?.server ?? UserDefaults.standard.string(forKey:"server").flatMap { try? MemosClient.normalizedServer($0) }
        let ranges = (references.images + references.links).filter { (AttachmentFiles.referencedName($0.destination,server:server) ?? $0.destination) == file.id }.map(\.range).sorted { $0.location > $1.location }
        var restoration = ReferenceRestoration(source:editor.textView.string,ranges:ranges)
        editor.textView.withUndoGroup("Remove Attachment") {
            if let remote = note.attachments.first(where:{ $0.name == file.id }) {
                changeAttachmentAssociation(Attachment(id:String(remote.name.dropFirst(12)),noteID:note.id,filename:remote.filename,mime:remote.type),associated:false)
            } else if file.id.hasPrefix("attachments/") {
                changeAttachmentAssociation(Attachment(id:String(file.id.dropFirst(12)),noteID:note.id,filename:file.name,mime:file.mime),associated:false)
            }
            for range in restoration.ranges.reversed() { editor.textView.insertText("",replacementRange:range) }
        }
        flush()
        updateAttachments(MarkdownAnalysis.parse(editor.textView.string))
        restoration.source = editor.textView.string
        showBriefNotice("Attachment removed",undo:.attachment(AttachmentRemoval(noteID:current?.id ?? note.id,wasDraft:wasDraft,file:file,store:store,restoration:restoration)))
    }
    private func restoreAttachment(_ removal: AttachmentRemoval) async throws {
        guard store === removal.store else { return }
        flush(); await saveQueue?.value
        guard store === removal.store else { return }
        if current?.id != removal.noteID {
            let saved = try await removal.store.note(removal.noteID)
            guard store === removal.store else { return }
            if let saved, !saved.deleted, saved.deleteAfter == nil {
                cache[saved.id] = saved; openNote(saved.id)
            } else if removal.wasDraft {
                newNote(notify:false)
            } else { throw MemoizeError.message("The original note is no longer available.") }
        }
        guard store === removal.store, let note = current else { return }
        let server = client?.server ?? UserDefaults.standard.string(forKey:"server").flatMap { try? MemosClient.normalizedServer($0) }
        let references = MarkdownAnalysis.parse(editor.textView.string)
        let alreadyReferenced = (references.images + references.links).contains { (AttachmentFiles.referencedName($0.destination,server:server) ?? $0.destination) == removal.file.id }
        let alreadyAssociated = note.attachments.contains { $0.name == removal.file.id }
        guard !alreadyReferenced || !alreadyAssociated else { return }
        let selection = editor.textView.selectedRange()
        var cursor = selection.location
        editor.textView.withUndoGroup("Restore Attachment") {
            if removal.file.id.hasPrefix("attachments/"), !alreadyAssociated {
                let image = Attachment(id:String(removal.file.id.dropFirst(12)),noteID:note.id,filename:removal.file.name,mime:removal.file.mime)
                changeAttachmentAssociation(image,associated:true)
            }
            if !alreadyReferenced {
                for insertion in removal.restoration.insertions(into:editor.textView.string).reversed() {
                    editor.textView.insertText(insertion.text,replacementRange:NSRange(location:insertion.location,length:0))
                    if insertion.location <= selection.location { cursor += (insertion.text as NSString).length }
                }
            }
        }
        editor.textView.setSelectedRange(NSRange(location:min(cursor,editor.textView.string.utf16.count),length:0))
        editor.panel.makeFirstResponder(editor.textView)
        flush(); await saveQueue?.value
        updateAttachments(MarkdownAnalysis.parse(editor.textView.string))
    }
    private func downloadAttachment(_ file: AttachedFile) {
        guard file.available else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (file.name as NSString).lastPathComponent
        panel.directoryURL = FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first
        panel.canCreateDirectories = true
        panel.beginSheetModal(for:editor.panel) { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            panel.orderOut(nil)
            Task {
                do {
                    try await Task.detached(priority:.userInitiated) { try AttachmentFiles.export(file.url,to:destination) }.value
                    showBriefNotice("Attachment downloaded")
                } catch { showError(error) }
            }
        }
    }
    @objc private func toggleNote() {
        let current: NotePresentation = NSApp.isHidden || !editor.panel.isVisible || editor.panel.isMiniaturized
            ? .hidden : (library.isVisible ? .withSidebar : .editor)
        if current.toggled == .hidden { hideApp() }
        else { showNoteAlone() }
    }
    private func collapseAuxiliaryViews() {
        library.hide()
        settings.loadedWindow?.orderOut(nil)
    }
    private func showNoteAlone() {
        collapseAuxiliaryViews()
        if current == nil { newNote(show:false) }
        editor.show()
    }
    private func applyNativePrivacy() {
        if NativeWindowPrivacy.isEnabled { captureMonitor.start() }
        else { captureMonitor.stop() }
        NativeWindowPrivacy.applyToAllWindows()
        editor.updateNativeCapturePrivacy(NativeWindowPrivacy.isEnabled,captured:captureMonitor.isCaptured)
    }
    func applicationWillUpdate(_ notification: Notification) {
        NativeWindowPrivacy.applyToAllWindows()
        editor?.updateNativeCapturePrivacy(NativeWindowPrivacy.isEnabled,captured:captureMonitor.isCaptured)
    }
    private func hideEditor() {
        flush(); rememberPosition(immediate:true)
        library.hide(); editor.panel.orderOut(nil)
    }
    @objc private func hideApp() { NSApp.hide(nil) }
    func applicationWillHide(_ notification: Notification) {
        collapseAuxiliaryViews()
        flush(); rememberPosition(immediate:true)
    }
    @objc private func newAction() { newNote() }
    private func toggleLibrary() {
        if library.isVisible, !NSApp.isHidden { library.hide(); editor.show() }
        else { library.show() }
    }
    @objc private func libraryAction() { toggleLibrary() }
    @objc private func cycleWindow() {
        if !library.focused { library.show() }
        else { editor.show() }
    }
    @objc private func globalSearchAction() { library.show(searching:true) }
    @objc private func findAction() { editor.find() }
    @objc private func settingsAction() { settings.show() }
    @objc private func olderAction() { navigate(1) }
    @objc private func newerAction() { navigate(-1) }
    @objc private func deleteAction() { deleteNote() }
    @objc private func syncAction() {
        flush()
        Task {
            await saveQueue?.value; try? await store?.retryFailures()
            if let sync { await sync.trigger(force:true) } else { await resumeConnection() }
        }
    }
    @objc private func exportNote() {
        guard let note = current else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Note.md"; panel.allowedContentTypes = [UTType(filenameExtension:"md") ?? .plainText]
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do { try note.content.write(to:url,atomically:true,encoding:.utf8) } catch { self.showError(error) }
        }
    }
    private func installMenus() {
        func item(_ title: String,_ action: Selector?,_ key: String = "",_ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title:title,action:action,keyEquivalent:key); item.target = self; item.keyEquivalentModifierMask = modifiers; return item
        }
        let menu = NSMenu()
        let app = NSMenu(); let about = item("About Memoize",#selector(NSApplication.orderFrontStandardAboutPanel(_:))); about.target = NSApp; app.addItem(about)
        let updates = NSMenuItem(title:"Check for Updates…",action:#selector(SPUStandardUpdaterController.checkForUpdates(_:)),keyEquivalent:"")
        updates.target = updater; updates.isEnabled = updater != nil; app.addItem(updates)
        app.addItem(.separator()); app.addItem(item("Settings…",#selector(settingsAction),",")); app.addItem(.separator())
        app.addItem(item("Hide Memoize",#selector(hideApp),"h"))
        let quit = item("Quit Memoize",#selector(NSApplication.terminate(_:)),"q"); quit.target = NSApp; app.addItem(quit)
        let appItem = NSMenuItem(); appItem.submenu = app; menu.addItem(appItem)
        let file = NSMenu(title:"File"); file.addItem(item("New Note",#selector(newAction),"n")); file.addItem(item("Delete Note",#selector(deleteAction),"",[])); file.addItem(item("Export Current Note…",#selector(exportNote))); file.addItem(item("Sync Now",#selector(syncAction),"r"))
        let fileItem = NSMenuItem(title:"File",action:nil,keyEquivalent:""); fileItem.submenu = file; menu.addItem(fileItem)
        file.addItem(.separator()); file.addItem(NSMenuItem(title:"Close Window",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w"))
        let edit = NSMenu(title:"Edit")
        for (title,selector,key) in [("Undo",Selector(("undo:")),"z"),("Redo",Selector(("redo:")),"Z"),("Cut",#selector(NSText.cut(_:)),"x"),("Copy",#selector(NSText.copy(_:)),"c"),("Paste",#selector(NSText.paste(_:)),"v"),("Select All",#selector(NSText.selectAll(_:)),"a")] {
            let action = NSMenuItem(title:title,action:selector,keyEquivalent:key); edit.addItem(action)
        }
        edit.addItem(.separator()); edit.addItem(item("Find in Note…",#selector(findAction),"f"))
        for (title,action,key) in [("Find Next",NSTextFinder.Action.nextMatch,"g"),("Find Previous",.previousMatch,"G")] {
            let find = NSMenuItem(title:title,action:#selector(NSResponder.performTextFinderAction(_:)),keyEquivalent:key); find.tag = action.rawValue; find.target = editor.textView; edit.addItem(find)
        }
        edit.addItem(item("Search All Notes…",#selector(globalSearchAction),"f",[.command,.shift]))
        let line = NSMenu(title:"Line")
        func key(_ scalar: Int) -> String { String(UnicodeScalar(UInt16(scalar))!) }
        for (title,selector,keyEquivalent,modifiers) in [
            ("Indent",#selector(SourceTextView.indentLines(_:)),"]",NSEvent.ModifierFlags.command),("Outdent",#selector(SourceTextView.outdentLines(_:)),"[",.command),
            ("Move Line Up",#selector(SourceTextView.moveLinesUp(_:)),key(NSUpArrowFunctionKey),.option),("Move Line Down",#selector(SourceTextView.moveLinesDown(_:)),key(NSDownArrowFunctionKey),.option),
            ("Copy Line Up",#selector(SourceTextView.copyLinesUp(_:)),key(NSUpArrowFunctionKey),[.option,.shift]),("Copy Line Down",#selector(SourceTextView.copyLinesDown(_:)),key(NSDownArrowFunctionKey),[.option,.shift]),
            ("Insert Line Below",#selector(SourceTextView.insertLineBelow(_:)),"\r",.command),("Insert Line Above",#selector(SourceTextView.insertLineAbove(_:)),"\r",[.command,.shift]),
            ("Delete Line",#selector(SourceTextView.deleteLines(_:)),"k",[.command,.shift]),("Select Line",#selector(SourceTextView.selectWholeLine(_:)),"l",.command)] {
            let action = NSMenuItem(title:title,action:selector,keyEquivalent:keyEquivalent); action.keyEquivalentModifierMask = modifiers; line.addItem(action)
        }
        let lineItem = NSMenuItem(title:"Line",action:nil,keyEquivalent:""); lineItem.submenu = line; edit.addItem(.separator()); edit.addItem(lineItem)
        let editItem = NSMenuItem(title:"Edit",action:nil,keyEquivalent:""); editItem.submenu = edit; menu.addItem(editItem)
        let window = NSMenu(title:"Window"); window.addItem(item("All Notes",#selector(libraryAction),"0"))
        window.addItem(item("Older Note",#selector(olderAction),key(NSLeftArrowFunctionKey),[.command,.option])); window.addItem(item("Newer Note",#selector(newerAction),key(NSRightArrowFunctionKey),[.command,.option]))
        window.addItem(.separator())
        window.addItem(item("Cycle Through Windows",#selector(cycleWindow),"`"))
        let reverseCycle = item("Cycle Through Windows",#selector(cycleWindow),"`",[.command,.shift])
        reverseCycle.isAlternate = true; window.addItem(reverseCycle)
        let windowItem = NSMenuItem(title:"Window",action:nil,keyEquivalent:""); windowItem.submenu = window; menu.addItem(windowItem); NSApp.windowsMenu = window; NSApp.mainMenu = menu
        let status = NSMenu()
        let toggle = item("Show / Hide Memoize",#selector(toggleNote)); toggle.setShortcut(for:.toggleNote); status.addItem(toggle)
        status.addItem(item("New Note",#selector(newAction)))
        let notes = item("All Notes",#selector(libraryAction)); notes.setShortcut(for:.toggleLibrary); status.addItem(notes); status.addItem(.separator())
        status.addItem(item("Sync Now",#selector(syncAction))); status.addItem(item("Settings…",#selector(settingsAction))); status.addItem(.separator())
        if let statusUpdates = updates.copy() as? NSMenuItem { status.addItem(statusUpdates) }
        let statusQuit = item("Quit Memoize",#selector(NSApplication.terminate(_:))); statusQuit.target = NSApp; status.addItem(statusQuit)
        presence.menu = status
        presence.apply(settings.model)
    }
    private func showError(_ error: any Error) { statusText = error.localizedDescription; syncState = .failed; showStatus(); library?.status.stringValue = statusText }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !editor.panel.isVisible || NSApp.isHidden || editor.panel.isMiniaturized { showNoteAlone() }
        else { editor.show() }
        return true
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        presence.apply(settings.model)
        Task { if let sync { await sync.schedule(after:0.5) } else { await resumeConnection() } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToQuit { return .terminateNow }
        if shuttingDown { return .terminateCancel }
        captureMonitor.stop()
        shuttingDown = true; rememberPosition(immediate:true); flush()
        Task {
            await noticeUndoTask?.value
            await finishAttachmentWrites(); flush()
            await saveQueue?.value; await positionTask?.value
            // A cleared draft still has its old text saved; quitting leaves it, so delete it.
            if diskError == nil { leaveDraft(undoable:false); await saveQueue?.value }
            if let diskError {
                let alert = NSAlert(); alert.messageText = "Your latest changes could not be saved."; alert.informativeText = diskError; alert.addButton(withTitle:"Keep Memoize Open"); alert.addButton(withTitle:"Export Note…")
                if alert.runModal() == .alertSecondButtonReturn { exportUnsaved() }
                shuttingDown = false
            } else { await sync?.stop(); readyToQuit = true; NSApp.terminate(nil) }
        }
        // Keep the normal run loop alive while Swift tasks flush their snapshots.
        // AppKit's terminateLater modal loop does not service the main actor reliably.
        return .terminateCancel
    }
    private func exportUnsaved() {
        let snapshots = Array(unsavedRecovery.values)
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.canCreateDirectories = true
        picker.prompt = "Export Unsaved Notes"
        picker.begin { response in
            guard response == .OK, let directory = picker.url else { return }
            do {
                for note in snapshots { try note.content.write(to:directory.appending(path:"Memoize-\(note.id).md"),atomically:true,encoding:.utf8) }
                self.showBriefNotice("Unsaved notes exported")
            } catch { self.showError(error) }
        }
    }
    /// A setup helper accepts the token over stdin, never in command-line arguments or files.
    /// Import is strictly read-only on the configured server.
    private func connectFromInput() async throws {
        guard let token = readLine(), !token.isEmpty else { throw MemoizeError.message("Missing token on stdin.") }
        guard let address = UserDefaults.standard.string(forKey:"server"), !address.isEmpty else { throw MemoizeError.message("Configure your Memos server in Settings first.") }
        let server = try MemosClient.normalizedServer(address)
        let unauthenticated = MemosClient(server:server,token:token)
        let user = try await unauthenticated.authenticate()
        let namespace = Credentials.namespace(server:server,user:user)
        try await Task.detached { try Credentials.save(token,account:namespace) }.value
        let api = MemosClient(server:server,token:token,user:user)
        let notes = try await api.list()
        try await openStore(namespace:namespace)
        for note in notes { try await store?.reconcile(note) }
        UserDefaults.standard.set(server.absoluteString,forKey:"server"); UserDefaults.standard.set(user,forKey:"user"); UserDefaults.standard.set(namespace,forKey:"namespace")
        FileHandle.standardOutput.write(Data("Connected. Token stored in Keychain; imported \(notes.count) notes without server writes.\n".utf8))
        readyToQuit = true; DispatchQueue.main.async { NSApp.terminate(nil) }
    }
}
