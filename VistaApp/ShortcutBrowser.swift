import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Observation

@MainActor @Observable final class ShortcutBrowserModel {
    private var displayDefaults:UserDefaults?
    private func saveDisplayPreferences() {
        displayDefaults?.set(["modified":showModified,"created":showCreated,"size":showSize,"tags":showTags,
                              "field":sort.field.rawValue,"ascending":sort.ascending],forKey:"browserDisplay.v1")
    }
    private func restoreDisplayPreferences(testing:Bool,reset:Bool) {
        let defaults=testing ? UserDefaults(suiteName:"org.peiyu66.Vista.BrowserPrototype.display-tests")! : .standard
        if reset {defaults.removeObject(forKey:"browserDisplay.v1")}
        if let value=defaults.dictionary(forKey:"browserDisplay.v1"),
           let modified=value["modified"] as? Bool,let created=value["created"] as? Bool,
           let size=value["size"] as? Bool,let tags=value["tags"] as? Bool,
           let field=value["field"] as? String,let parsed=DirectorySort.Field(rawValue:field),
           let ascending=value["ascending"] as? Bool {
            showModified=modified;showCreated=created;showSize=size;showTags=tags
            sort=DirectorySort(field:parsed,ascending:ascending)
        }
        displayDefaults=defaults
    }
    private var capabilityTask:Task<Void,Never>?
    private var sampledFolders:Set<String>=[]
    private var bonjourAttempted:Set<UUID>=[]
    private var localTagEvidence:Set<UUID>=[]
    private var localTagProbedCount=0
    var tagsAvailable:Bool {
        guard let source,!isHostRoot else{return false}
        return source.kind == .local ? localTagEvidence.contains(source.id):source.providesFinderTags
    }
    var tagsVisible:Bool {showTags && tagsAvailable}
    private var refreshTagSort=false
    private var tagsNeeded:Bool {tagsAvailable && (showTags || (refreshTagSort && sort.field == .tags))}
    private var refreshFixtureRevision=0
    private var automaticTagRefreshAttempted=false
    func refreshDirectory() {refreshDirectory(recoveringTags:false)}
    private func refreshDirectory(recoveringTags:Bool) {
        guard let source else{return}
        let path=components,session=sessions.existingSession(for:sessionKey(source.id,path))
        if !recoveringTags {listingRevision += 1}
        cancelListing();automaticTagRefreshAttempted=recoveringTags;refreshTagSort=sort.field == .tags
        entries=[];nextOffset=0;error=nil;notice=nil;selection=nil;listingSession=nil
        parentEntries=[];parentOffset=belowShortcutRoot ? 0:nil;parentError=nil
        sampledFolders.removeAll();bonjourAttempted.remove(source.id)
        let token=generation
        loading=true
        request=Task {
            if let session {await session.invalidateDirectory(DirectoryPath(mediaPath(path,source:source)))}
            if source.kind == .local,let local=localProviders[source.id] {await local.invalidate()}
            guard !Task.isCancelled,token==generation else{return}
            #if DEBUG
            if testing {refreshFixtureRevision += 1}
            #endif
            loading=false;loadMore()
        }
    }
    private let finderTagHistoryStore:FinderTagHistoryStore
    private var finderTagHistory:[UUID:FinderTagHistory] = [:]
    private var dirtyFinderTagHistory:Set<UUID> = []
    private var tagWriteInFlight = false

    private var finderTagWriteFixture: Bool {
        #if DEBUG
        testing && ProcessInfo.processInfo.arguments.contains("--finder-tag-write-fixture")
        #else
        false
        #endif
    }
    private func tagHistory(for source:UUID) -> FinderTagHistory? {
        if let history=finderTagHistory[source] {return history}
        guard let history=try? finderTagHistoryStore.load(for:source) else {return nil}
        finderTagHistory[source]=history
        return history
    }
    private func rememberFinderTags(_ state:FinderTagState,source:SavedSource,explicitlyAdded:FinderTag?=nil) {
        guard source.kind == .smb || finderTagWriteFixture,case .loaded(let tags)=state,!tags.isEmpty,
              tagHistory(for:source.id) != nil else {return}
        if finderTagHistory[source.id]?.remember(tags,explicitlyAdded:explicitlyAdded) == true {
            dirtyFinderTagHistory.insert(source.id)
        }
    }
    private func saveFinderTagHistory(for source:UUID) {
        guard dirtyFinderTagHistory.contains(source),let history=finderTagHistory[source] else {return}
        do {
            try finderTagHistoryStore.save(history,for:source)
            dirtyFinderTagHistory.remove(source)
        } catch {notice=VistaL10n.text("無法保存標籤候選。")}
    }
    func suggestedFinderTags(excluding applied:[FinderTag]) -> [FinderTag] {
        guard let source else {return []}
        // Reading all currently loaded rows never requires extra SMB requests.
        let current=entries.flatMap { entry -> [FinderTag] in
            if case .loaded(let tags)=entry.finderTags {return tags}
            return []
        }
        return (finderTagHistory[source.id] ?? FinderTagHistory()).suggestions(current:current,excluding:applied)
    }
    func forgetSuggestedFinderTag(_ tag:FinderTag,on target:FinderTagTarget) -> String? {
        guard sourceID==target.sourceID,components==target.path,generation==target.generation,
              let entry=entries.first(where:{$0.id==target.entry.id}),
              !entry.finderTags.displayTags.contains(where:{FinderTagParser.nameKey($0.name)==FinderTagParser.nameKey(tag.name)})
        else {return VistaL10n.text("檔案列表已變更，請重新長按標籤欄。")}
        guard var history=tagHistory(for:target.sourceID) else {return VistaL10n.text("無法保存標籤候選。")}
        history.forget(tag)
        do {
            try finderTagHistoryStore.save(history,for:target.sourceID)
            finderTagHistory[target.sourceID]=history
            dirtyFinderTagHistory.remove(target.sourceID)
            return nil
        } catch {return VistaL10n.text("無法保存標籤候選。")}
    }
    func canAddFinderTag(_ entry: FileEntry) -> Bool {
        !loading && !tagsLoading && finderTagEditAllowed(entry)
    }
    private func finderTagEditAllowed(_ entry: FileEntry) -> Bool {
        guard tagsVisible,!editing,!isHostRoot,!tagWriteInFlight,!deletingFile,playback == nil,
              let source,(source.kind == .smb || finderTagWriteFixture),entry.kind == .video,entry.isBrowserVisible,
              SavedLocations.validComponent(entry.name),!entry.name.contains(":"),
              entry.finderTags.isConfirmed || entry.finderTags == .unavailable else {return false}
        if finderTagWriteFixture {return true}
        return !testing && !source.isDemo && listingSession != nil && entry.byteSize != nil && entry.modifiedAt != nil
    }
    struct FinderTagTarget {
        let sourceID: UUID
        let path: [String]
        let generation: Int
        let entry: FileEntry
    }
    func finderTagTarget(_ entry: FileEntry) -> FinderTagTarget? {
        guard let sourceID, canAddFinderTag(entry) else {return nil}
        return FinderTagTarget(sourceID:sourceID,path:components,generation:generation,entry:entry)
    }
    func editFinderTag(_ edit: FinderTagParser.Edit, on target: FinderTagTarget,manuallyEntered:Bool) async -> String? {
        let requested=target.entry
        guard let source, source.id==target.sourceID,components==target.path,generation==target.generation,
              let entry=entries.first(where:{$0.id==requested.id}),
              entry.byteSize==requested.byteSize,entry.modifiedAt==requested.modifiedAt,
              entry.createdAt==requested.createdAt else {
            return VistaL10n.text("檔案列表已變更，請重新長按標籤欄。")
        }
        // Once the popover captured a live row, an incidental tag refresh must not reject a keyboard submission.
        guard finderTagEditAllowed(entry) else {return VistaL10n.text("此檔案暫時無法修改標籤。")}
        let token=generation, path=components, session=listingSession
        let diagnostics=LifecycleDiagnostics.shared
        let trace=VistaDiagnostics.enabled ? diagnostics.nextID() : 0
        let traceContext=LifecycleRequestContext(request:trace)
        var phase:Double=1
        func record(_ outcome:Double,reason:SMBDirectoryProvider.FinderTagWriteFailure?=nil) {
            guard VistaDiagnostics.enabled else {return}
            var fields:[LifecycleField:Double]=[.request:Double(trace),.phase:phase,.outcome:outcome]
            if let reason {fields[.detail]=Double(reason.rawValue)}
            diagnostics.record(.finderTagEdit,fields)
        }
        tagWriteInFlight=true
        let resumeRead=tagsLoading
        if resumeRead {tagRevision += 1;tagTask?.cancel();tagTask=nil;tagsLoading=false}
        defer {
            tagWriteInFlight=false
            if resumeRead,generation==token {loadTags()}
        }
        do {
            let directory=DirectoryPath(mediaPath(path,source:source))
            func write(isRetry:Bool) async throws -> FinderTagState {
                if finderTagWriteFixture {
                    #if DEBUG
                    let flags=ProcessInfo.processInfo.arguments
                    if flags.contains("--finder-tag-write-denied") {
                        throw SMBDirectoryProvider.FinderTagWriteFailure.denied
                    }
                    if flags.contains("--finder-tag-write-unconfirmed-first") && !isRetry {
                        throw SMBDirectoryProvider.FinderTagWriteFailure.unconfirmed
                    }
                    if flags.contains("--finder-tag-write-fail-once") && !isRetry {
                        throw SMBDirectoryProvider.FinderTagWriteFailure.failed
                    }
                    #endif
                    let before=entry.finderTags.displayTags
                    let raw = entry.finderTags == .unavailable ? nil : try PropertyListSerialization.data(
                        fromPropertyList:before.map{"\($0.name)\n\($0.color)"},format:.binary,options:0)
                    return (try FinderTagParser.editing(edit,in:raw) ?? raw).map(FinderTagParser.parse) ?? .loaded([])
                }
                guard let session else {throw SMBDirectoryProvider.FinderTagWriteFailure.unavailable}
                return try await LifecycleContext.$request.withValue(traceContext) {
                    try await session.editFinderTag(edit,on:entry,in:directory)
                }
            }
            let result: FinderTagState
            do {result=try await write(isRetry:false)}
            catch SMBDirectoryProvider.FinderTagWriteFailure.failed {
                // Generic failures here are before a write that could have reached the server.
                // Possible writes without confirmation are separately reported as .unconfirmed.
                record(2,reason:.failed)
                phase=2
                try Task.checkCancellation()
                guard generation==token,sourceID==source.id,components==path,playback==nil else {record(1);return nil}
                if !finderTagWriteFixture {
                    guard let session else {throw SMBDirectoryProvider.FinderTagWriteFailure.unavailable}
                    try await LifecycleContext.$request.withValue(traceContext) {
                        try await session.refreshFinderTagTarget(entry,in:directory)
                    }
                }
                try Task.checkCancellation()
                guard generation==token,sourceID==source.id,components==path,playback==nil else {record(1);return nil}
                record(0)
                phase=3
                result=try await write(isRetry:true)
            }
            record(0)
            guard generation==token,sourceID==source.id,components==path else {return nil}
            if let index=entries.firstIndex(where:{$0.id==entry.id}) {
                entries[index].finderTags=result
                rememberFinderTags(result,source:source,explicitlyAdded:manuallyEntered && edit.shouldExist ? edit.tag:nil)
                saveFinderTagHistory(for:source.id)
                if sort.field == .tags {finishTagSort()}
            }
            return nil
        } catch {
            guard !Task.isCancelled,generation==token,sourceID==source.id,components==path else {record(1);return nil}
            let reason=error as? SMBDirectoryProvider.FinderTagWriteFailure
            record(2,reason:reason ?? .failed)
            switch reason {
            case .denied:return VistaL10n.text("目前帳號無法寫入標籤。")
            case .unsupported:return VistaL10n.text("此分享不支援寫入 Finder 標籤。")
            case .targetChanged:return VistaL10n.text("檔案已變更，請重新整理後再試。")
            case .invalidExistingTags:return VistaL10n.text("無法讀取原有標籤，未進行修改。")
            case .limit:return VistaL10n.text("標籤超過可安全寫入的限制。")
            case .unconfirmed:
                if generation==token,sourceID==source.id,components==path,
                   let index=entries.firstIndex(where:{$0.id==entry.id}) {entries[index].finderTags = .failed}
                return VistaL10n.text("無法確認標籤是否已寫入。請先重新整理。")
            default:return VistaL10n.text("伺服器未接受標籤變更，請重新整理後再試。")
            }
        }
    }

    struct FileDeletion {
        let sourceID: UUID
        let path: [String]
        let entry: FileEntry
    }
    private(set) var deletingFile = false
    private var deletedFixtureEntries: Set<String> = []
    var deleteFixtureEnabled: Bool {
        #if DEBUG
        testing && ProcessInfo.processInfo.arguments.contains("--smb-delete-fixture")
        #else
        false
        #endif
    }
    func fileDeletionCandidate(_ entry: FileEntry) -> FileDeletion? {
        guard let source, !editing, !isHostRoot, !deletingFile, playback == nil, entry.kind == .video,
              entry.isBrowserVisible, SavedLocations.validComponent(entry.name), !entry.name.contains(":"),
              entries.contains(where: { $0.id == entry.id }) else { return nil }
        if deleteFixtureEnabled {
            guard !ProcessInfo.processInfo.arguments.contains("--smb-delete-fixture-off") else { return nil }
        } else {
            guard !testing, !source.isDemo, source.kind == .smb, source.showsSMBDeleteOption == true, listingSession != nil,
                  entry.byteSize != nil, entry.modifiedAt != nil else { return nil }
        }
        return FileDeletion(sourceID: source.id, path: components, entry: entry)
    }
    func deleteFile(_ target: FileDeletion) {
        let entry = target.entry
        guard let source, source.id == target.sourceID, components == target.path,
              fileDeletionCandidate(entry) != nil else { return }
        let directory = DirectoryPath(mediaPath(target.path, source: source))
        let session = listingSession
        let token = generation
        deletingFile = true
        notice = nil
        Task {
            defer { deletingFile = false }
            do {
                let removed: Bool
                if deleteFixtureEnabled {
                    if ProcessInfo.processInfo.arguments.contains("--smb-delete-denied") { throw POSIXError(.EACCES) }
                    removed = deletedFixtureEntries.insert(entry.name).inserted
                } else if let session {
                    removed = try await session.removeListedVideo(entry, in: directory)
                } else { return }
                guard generation == token, sourceID == target.sourceID, components == target.path else { return }
                if removed { reloadRightAfterFileChange() }
                else { notice = VistaL10n.text("檔案已變更或無法核對，未刪除。請重新整理後再試。") }
            } catch {
                guard generation == token, sourceID == target.sourceID, components == target.path else { return }
                switch SMBDirectoryProvider.recoveryDisposition(for: error) {
                case .permissionDenied, .authenticationRequired:
                    notice = VistaL10n.text("目前登入的帳號無法刪除此檔案。")
                case .serverRejected:
                    notice = VistaL10n.text("伺服器拒絕刪除，檔案可能正在使用。")
                default:
                    if let session { await session.invalidateDirectory(directory) }
                    guard generation == token, sourceID == target.sourceID, components == target.path else { return }
                    reloadRightAfterFileChange()
                    notice = VistaL10n.text("無法確認刪除結果，已重新查詢資料夾。")
                }
            }
        }
    }
    private func reloadRightAfterFileChange() {
        // New provider snapshot means old offsets and in-flight results are no longer valid.
        request?.cancel()
        generation += 1
        capabilityTask?.cancel(); capabilityTask = nil
        tagRevision += 1; tagTask?.cancel(); tagsLoading = false
        tagsPaused = false; refreshTagSort = sort.field == .tags
        tagSortMessage = nil; tagProgress = 0; tagUnresolved = 0
        // Keep the left listing, selection and layout. Restart only a pending left request.
        if parentLoading { parentRequest?.cancel(); parentLoading = false; loadParent() }
        entries = []; nextOffset = 0; error = nil; selection = nil; listingSession = nil
        loading = false
        loadMore()
    }
    var visibleSort:DirectorySort {sort.field == .tags && !tagsAvailable ? DirectorySort():sort}
    private func recordTagEvidence(id:UUID,endpoint:String) {
        guard let index=saved.sources.firstIndex(where:{$0.id==id}),
              TagSupportEvidence.endpoint(saved.sources[index].server)==TagSupportEvidence.endpoint(endpoint) else{return}
        saved.sources[index].tagEvidenceEndpoint=TagSupportEvidence.endpoint(endpoint)
        persist()
        if sourceID==id {tagsVisibilityChanged()}
    }
    private func detectTagSupport() {
        if let source,source.kind == .local {
            detectLocalTagSupport(source)
            return
        }
        guard let source,source.kind == .smb,!source.providesFinderTags,
              capabilityTask==nil else{return}
        let token=generation,path=components,key=sessionKey(source.id,path)+"/"+path.dropFirst().joined(separator:"/")
        let samples=Array(entries.prefix(TagSupportEvidence.sampleLimit)).map {
            (mediaPath(path,source:source)+[$0.name]).joined(separator:"/")
        }
        let session=sessions.existingSession(for:sessionKey(source.id,path))
        let checkBonjour = !bonjourAttempted.contains(source.id)
        let checkSamples = !path.isEmpty && !samples.isEmpty && !sampledFolders.contains(key) && session != nil
        guard checkBonjour || checkSamples else{return}
        capabilityTask=Task {
            #if DEBUG
            if testing {
                try? await Task.sleep(for:.milliseconds(100))
                guard !Task.isCancelled,token==generation else{return}
                bonjourAttempted.insert(source.id);sampledFolders.insert(key);capabilityTask=nil
                if ProcessInfo.processInfo.arguments.contains("--tag-capability-positive") {
                    recordTagEvidence(id:source.id,endpoint:source.server)
                }
                return
            }
            #endif
            var positive=false
            if checkBonjour {
                positive=await BonjourTagProbe().check(server:source.server)
                guard !Task.isCancelled,token==generation else{return}
                bonjourAttempted.insert(source.id)
            }
            if !positive,checkSamples,let session {
                positive=(try? await session.hasFinderEvidence(paths:samples)) == true
                guard !Task.isCancelled,token==generation,sessions.containsSession(session,for:sessionKey(source.id,path)) else{return}
                if sampledFolders.count>=64 {sampledFolders.removeAll()}
                sampledFolders.insert(key)
            }
            capabilityTask=nil
            if positive {recordTagEvidence(id:source.id,endpoint:source.server)}
        }
    }
    private func detectLocalTagSupport(_ source:SavedSource) {
        guard !localTagEvidence.contains(source.id),capabilityTask==nil else{return}
        let token=generation,path=components,start=localTagProbedCount
        let samples=Array(entries.dropFirst(start).prefix(250)).map(\.name)
        // Probe the folder itself once even when it has no displayed children.
        guard start==0 || !samples.isEmpty else{return}
        capabilityTask=Task {
            let positive:Bool
            do {
                positive=try await localProvider(source).hasFinderTagEvidence(at:DirectoryPath(path),names:samples,includeDirectory:start==0)
            } catch {positive=false}
            guard !Task.isCancelled,token==generation,sourceID==source.id,components==path else{return}
            localTagProbedCount=start+samples.count
            capabilityTask=nil
            if positive {
                localTagEvidence.insert(source.id)
                tagsVisibilityChanged()
            } else if localTagProbedCount<entries.count {
                detectLocalTagSupport(source)
            }
        }
    }
    var saved: SavedLocations
    var editing=false
    var sourceID: UUID?
    var components: [String]=[]
    var shortcutID: UUID?
    var sort=DirectorySort() {didSet {saveDisplayPreferences()}}
    var showModified=true {didSet {saveDisplayPreferences()}}
    var showCreated=false {didSet {saveDisplayPreferences()}}
    var showTags=false {didSet {saveDisplayPreferences()}}
    var tagsLoading=false
    private var tagTask:Task<Void,Never>?
    private var tagRevision=0
    var tagsPaused=false
    var tagProgress=0
    var tagSortMessage:String?
    var tagUnresolved=0
    var tagReportVisible:Bool {tagsNeeded && !editing && (loading || tagsLoading || tagsPaused || tagUnresolved>0)}
    var tagTestValue:String {
        #if DEBUG
        if testing,tagsVisible,!loading,!tagsLoading,nextOffset==nil,entries.allSatisfy({$0.finderTags.isResolvedForSorting}) {return "tags-complete:\(entries.count)"}
        #endif
        return ""
    }
    var fullTagSortRunning:Bool {tagsNeeded && !editing && !tagsPaused && (loading || tagsLoading)}
    func cancelTagSort() {
        tagRevision += 1;tagTask?.cancel();request?.cancel();parentRequest?.cancel();generation += 1
        parentLoading=false;loading=false;tagsLoading=false;tagsPaused=true
        tagSortMessage=VistaL10n.text("已暫停標籤讀取");tagUnresolved=0
    }
    func resumeTags() {tagsPaused=false;loadTags()}
    func sortAvailableTags() {
        entries=sort.sorted(entries)
        tagSortMessage=VistaL10n.text("已排序已取得的標籤；%@ 項未確認" , String(describing: tagUnresolved))
    }

    var showSize=true {didSet {saveDisplayPreferences()}}
    func sortBy(_ field:DirectorySort.Field) {
        if field == .tags,sort.field == .tags,!loading,!tagsLoading,tagUnresolved==0,nextOffset==nil,entries.allSatisfy({$0.finderTags.isResolvedForSorting}) {
            sort.ascending.toggle();entries=sort.sorted(entries);return
        }
        sort=DirectorySort(field:field,ascending:sort.field == field ? !sort.ascending:true)
        if let sourceID {browse(source:sourceID,path:components)}
    }
    // A new navigation or explicit refresh owns fresh scroll and lazy-row state.
    // Pagination, tag recovery and playback keep the current presentation identity.
    private(set) var listingRevision=0
    var entries: [FileEntry]=[]
    var parentEntries: [FileEntry]=[]
    var parentOffset: Int?
    var parentLoading=false
    var parentError: String?
    private var parentRequest: Task<Void,Never>?
    var nextOffset: Int?
    var loading=false
    var error: String?
    var notice: String?
    var showingConnection=false
    var connectionSourceID: UUID?
    var reauthenticating=false
    private var returnAfterAuthentication=false
    var offerFallbackAuthentication=false
    var fallbackAuthentication=false
    var manualShare=""
    var connecting=false
    var server=""
    var username=""
    var password=""
    var draftShowsSMBDeleteOption = false
    var connectionName=""
    var selection: String?
    var playback:BrowserPlayback?
    private var generation=0
    private var request: Task<Void,Never>?
    private var connectionTask: Task<Void,Never>?
    private let sessions=DirectoryReadRecovery<SMBDirectoryProvider>()
    private var listingSession:SMBDirectoryProvider?
    private var localProviders:[UUID:LocalDirectoryProvider]=[:]
    private var normalContext: (UUID,[String],UUID?)?
    private let testing:Bool
    private var storageHealthy=true
    private let store: SavedLocationStore
    private let credentials:SMBCredentialStore
    private var syntheticAuthentication:Bool {
        #if DEBUG
        testing && ProcessInfo.processInfo.arguments.contains("--saved-login-fixture")
        #else
        false
        #endif
    }
    var source: SavedSource? { saved.sources.first {$0.id==sourceID} }
    var isHostRoot:Bool {source?.isFolderSource == false && source != nil && components.isEmpty}
    func sessionKey(_ id:UUID,_ path:[String])->String {id.uuidString+"/"+(path.first ?? "")}
    func mediaPath(_ path:[String],source:SavedSource)->[String] {source.isFolderSource ? path:Array(path.dropFirst())}
    func openManualShare() {
        let name=manualShare.trimmingCharacters(in:.whitespacesAndNewlines)
        guard isHostRoot,SavedLocations.validComponent(name),let sourceID else{error=VistaL10n.text("請輸入有效分享名稱。");return}
        browse(source:sourceID,path:[name])
    }
    private var localFolderTitle:String?
    var currentTitle: String { (source?.kind == .local ? localFolderTitle:nil) ?? components.last ?? source?.share.nonempty ?? source?.name ?? VistaL10n.text("資料夾") }
    var activeShortcut: FolderShortcut? { saved.shortcuts.first {$0.id==shortcutID && $0.sourceID==sourceID} }
    var belowShortcutRoot: Bool {
        guard !editing,let root=activeShortcut?.components else {return false}
        return components.count>root.count && components.starts(with:root)
    }
    var canGoBack: Bool { editing ? !components.isEmpty : belowShortcutRoot }
    var parentTitle: String { components.dropLast().last ?? source?.share.nonempty ?? source?.name ?? VistaL10n.text("資料夾") }
    func home() {guard let item=activeShortcut,!editing else{return};selectShortcut(item)}
    var alreadySaved: Bool { saved.shortcuts.contains {$0.sourceID==sourceID && $0.components==components} }
    init(testFixture: Bool=false, resetFixture: Bool=false) {
        testing=testFixture
        credentials=SMBCredentialStore(service:testFixture ? "org.peiyu66.Vista.BrowserPrototype.ui-test-only":"org.peiyu66.Vista.BrowserPrototype.smb.v1")
        let root=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        store=SavedLocationStore(url:root.appendingPathComponent(testFixture ? "shortcut-ui-fixture.json" : "saved-locations.json"))
        let tagDirectory=root.appendingPathComponent(testFixture ? "FinderTagHistoryUITest":"FinderTagHistory.v1",isDirectory:true)
        finderTagHistoryStore=FinderTagHistoryStore(directory:tagDirectory)
        if testFixture && resetFixture {try? FileManager.default.removeItem(at:tagDirectory)}
        do {
            if testFixture && resetFixture { try store.save(.emptyPrototype) }
            saved=try store.load()
            if !testFixture {let clean=saved.removingDemos();if clean != saved {try store.save(clean)};saved=clean}
            #if DEBUG
            if testFixture,resetFixture,ProcessInfo.processInfo.arguments.contains("--local-files-fixture") {
                let folder=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("VistaLocalUITestFixture")
                try FileManager.default.createDirectory(at:folder.appendingPathComponent("Child/Grandchild"),withIntermediateDirectories:true)
                try Data([1,2,3]).write(to:folder.appendingPathComponent("visible.txt"))
                try Data().write(to:folder.appendingPathComponent(".hidden"))
                var local=SavedSource(kind:.local,name:"Local Test Folder")
                local.localBookmark=try LocalDirectoryProvider.bookmark(for:folder)
                saved=SavedLocations(sources:[local]);try store.save(saved)
            }
            if testFixture,resetFixture,ProcessInfo.processInfo.arguments.contains("--source-settings-fixture") {
                var source=SavedSource(kind:.smb,name:"測試分享",server:"test-nas.example.test",share:"Videos",username:"original-user")
                if ProcessInfo.processInfo.arguments.contains("--legacy-tag-mac") {source.tagPolicy = .mac}
                saved.sources.append(source)
                if ProcessInfo.processInfo.arguments.contains("--smb-delete-settings-fixture") {
                    saved.sources.append(SavedSource(kind:.smb,name:"第二個 SMB",server:"other-nas.example.test",username:"other-user"))
                }
                if ProcessInfo.processInfo.arguments.contains("--source-shortcut-fixture") {saved.shortcuts.append(FolderShortcut(sourceID:source.id,components:["Movies"],name:"保留的捷徑"));saved.shortcuts.append(FolderShortcut(sourceID:source.id,components:[],name:"分享根捷徑"));saved.shortcuts.append(FolderShortcut(sourceID:saved.sources[0].id,components:["影片"],name:"其他主機外的捷徑"))}
                saved=saved.migratedHosts()
                if ProcessInfo.processInfo.arguments.contains("--saved-login-fixture"),let index=saved.sources.firstIndex(where:{$0.id==source.id}) {
                    let reference=UUID();saved.sources[index].credentialID=reference
                    try credentials.save("synthetic-old",for:reference)
                    saved.lastShortcutID=saved.shortcuts.first(where:{$0.sourceID==source.id})?.id
                }
                try store.save(saved)
            }
            #endif
        } catch {
            saved = testFixture ? .emptyPrototype : .empty; storageHealthy=false; notice=VistaL10n.text("無法讀取已保存的設定；原資料保留，本次不會覆寫。")
        }
        restoreDisplayPreferences(testing:testFixture,reset:resetFixture || (testFixture && !ProcessInfo.processInfo.arguments.contains("--persist-display-test")))
    }
    private func localProvider(_ source:SavedSource)throws->LocalDirectoryProvider {
        if let value=localProviders[source.id] {return value}
        guard let bookmark=source.localBookmark else {throw LocalFolderFailure.permission}
        let value=try LocalDirectoryProvider(bookmark:bookmark);localProviders[source.id]=value;return value
    }
    func importLocalFolder(_ url:URL,replacing id:UUID?=nil) {
        guard editing,storageHealthy else{return}
        do {
            let bookmark=try LocalDirectoryProvider.bookmark(for:url)
            var candidate=saved
            if let id,let index=candidate.sources.firstIndex(where:{$0.id==id && $0.kind == .local}) {
                guard let old=candidate.sources[index].localBookmark else {throw LocalFolderFailure.permission}
                var stale=false
                let previous=try URL(resolvingBookmarkData:old,options:[.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
                guard previous.standardizedFileURL == url.standardizedFileURL else {
                    notice=VistaL10n.text("請選取原資料夾；其他資料夾請使用加入資料夾。");return
                }
                candidate.sources[index].localBookmark=bookmark
                try store.save(candidate);saved=candidate;localProviders[id]=nil;localTagEvidence.remove(id)
                browse(source:id,path:[])
            } else {
                var source=SavedSource(kind:.local,name:LocalDirectoryProvider.displayName(for:url))
                source.localBookmark=bookmark;candidate.sources.append(source)
                try store.save(candidate);saved=candidate;browse(source:source.id,path:[])
            }
            notice=nil
        } catch {notice=VistaL10n.text("無法取得資料夾存取權，請重新選取；原捷徑保留。")}
    }
    func start() {
        guard sourceID==nil, !editing else { return }
        #if DEBUG
        if testing,!syntheticAuthentication,ProcessInfo.processInfo.arguments.contains("--source-settings-fixture") {return}
        #endif
        if let first=saved.shortcuts.first(where:{$0.id==saved.lastShortcutID}) ?? saved.shortcuts.first { selectShortcut(first) }
    }
    func toggleEditing() {
        error=nil; notice=nil; selection=nil
        if !editing {
            if let sourceID { normalContext=(sourceID,components,shortcutID) }
            parentRequest?.cancel(); parentLoading=false; editing=true
        } else {
            editing=false; showingConnection=false; password=""; connectionTask?.cancel(); connecting=false
            if let previous=normalContext, saved.shortcuts.contains(where:{$0.id==previous.2}) {
                shortcutID=previous.2; browse(source:previous.0,path:previous.1)
            } else if let first=saved.shortcuts.first { selectShortcut(first) }
            else { cancelListing(); sourceID=nil; entries=[]; components=[]; shortcutID=nil }
        }
    }
    func selectShortcut(_ item: FolderShortcut) {
        guard !editing else { return }
        shortcutID=item.id; saved.lastShortcutID=item.id; persist()
        browse(source:item.sourceID,path:item.components)
    }
    func selectSource(_ item: SavedSource) {
        guard editing else { return }
        connectionTask?.cancel(); connecting=false; shortcutID=nil; showingConnection=false; password="";manualShare=""
        browse(source:item.id,path:[])
    }
    private var diagnosticNavigation:UInt64=0
    func browse(source id: UUID,path: [String]) {
        localFolderTitle=nil
        guard path.allSatisfy(SavedLocations.validComponent) else { return }
        listingRevision += 1
        let nextNavigation=LifecycleDiagnostics.shared.nextID(),target=saved.sources.first{$0.id==id}
        LifecycleDiagnostics.shared.record(.browseIntent,[.navigation:Double(nextNavigation),.generation:Double(generation+1),.sourceKind:target == nil ? 3:target?.isDemo == true ? 0:target?.kind == .local ? 2:1])
        cancelListing(); sourceID=id;components=path;entries=[];nextOffset=0;error=nil;notice=nil;selection=nil;listingSession=nil
        parentEntries=[];parentOffset=belowShortcutRoot ? 0:nil;parentError=nil
        diagnosticNavigation=nextNavigation
        loadMore()
    }
    private func cancelListing() { automaticTagRefreshAttempted=false; LifecycleDiagnostics.shared.record(.cancelRequested,[.navigation:Double(diagnosticNavigation),.generation:Double(generation)]);refreshTagSort=false; capabilityTask?.cancel();capabilityTask=nil;localTagProbedCount=0; tagRevision += 1;tagTask?.cancel();tagsLoading=false;tagSortMessage=nil;tagProgress=0;tagUnresolved=0;tagsPaused=false;generation += 1;request?.cancel();parentRequest?.cancel();loading=false;parentLoading=false }
    func back() { guard let sourceID,canGoBack else {return};browse(source:sourceID,path:Array(components.dropLast())) }
    func open(_ entry: FileEntry) {
        guard entries.contains(entry), let sourceID else {return}
        if entry.kind == .directory {browse(source:sourceID,path:components+[entry.name])}
        else {
            selection=entry.id
            guard entry.kind == .video,let source else {notice=VistaL10n.text("此檔案不是可播放的影片。");return}
            let directory=DirectoryPath(mediaPath(components,source:source))
            let mediaSource:any MediaByteSource
            if source.kind == .local {
                do {mediaSource=try localProvider(source)} catch {notice=VistaL10n.text("請在編輯模式重新授權本機資料夾。");return}
            } else if source.isDemo {mediaSource=DemoMediaSource()}
            else if let session=sessions.existingSession(for:sessionKey(source.id,components)) {mediaSource=session}
            else {notice=VistaL10n.text("連線已失效，請重新開啟資料夾。");return}
            let playbackID=UUID()
            let sourceFactory:(@MainActor (MediaFile) throws -> any MediaByteSource)?
            if let borrowed=mediaSource as? SMBDirectoryProvider {
                let share=components.first ?? source.share
                let stillCurrent:@MainActor @Sendable () ->Bool = { [weak self] in
                    guard let self,self.playback?.id==playbackID,
                          let latest=self.saved.sources.first(where:{$0.id==source.id}) else{return false}
                    return latest.kind==source.kind && latest.server==source.server && latest.share==source.share &&
                        latest.username==source.username && latest.credentialID==source.credentialID
                }
                sourceFactory={ [weak self] file in
                    guard let self,stillCurrent() else{throw CancellationError()}
                    let recovering = PlaybackRecoveringSource(file:file,initial:SMBPlaybackSession(provider:borrowed),
                        metadata:{session,file in try await session.metadata(for:file)},
                        makeFresh:{ [weak self] in
                            guard let self,stillCurrent() else{throw CancellationError()}
                            guard let secret=try self.credentials.load(for:source.credentialID ?? source.id) else{throw SMBCredentialStore.Failure.unavailable}
                            LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.connect)
                            let fresh=try await SMBDirectoryProvider.connectFreshForRecovery(
                                input:ConnectionInput(server:source.server,share:share,username:source.username),password:secret)
                            return SMBPlaybackSession(provider:fresh)
                        },retire:{session in try await session.retireForPlaybackRecovery()},
                        finish:{session in try await session.finishPlayback()},
                        sourceDrain:{session in await session.awaitSourceOperationsDrained()},
                        shouldRecover:{SMBPlaybackSession.recoveryDisposition(for:$0).allowsFreshRecovery},
                        shouldJoinExistingRecovery:{($0 as? SMBPlaybackReadFailure) == .retired},
                        isCurrent:stillCurrent)
                    return PlaybackPrefetchSource(file:file,source:recovering)
                }
            } else {sourceFactory=nil}
            notice=nil
            playback=BrowserPlayback(id:playbackID,selection:PlaybackSelection(directory:directory,file:entry),source:mediaSource,sourceFactory:sourceFactory,isDemo:source.isDemo,
                preferenceSource:source.kind == .local ? .local(id:source.id):source.isDemo ? .demo:.smb(server:source.server,share:components.first ?? source.share,account:source.username))
        }
    }
    func nextPlayback(after previous:PlaybackSelection) async throws ->PlaybackSelection? {
        try await adjacentPlayback(from:previous,backward:false)
    }
    func previousPlayback(before previous:PlaybackSelection) async throws ->PlaybackSelection? {
        try await adjacentPlayback(from:previous,backward:true)
    }
    private func adjacentPlayback(from previous:PlaybackSelection,backward:Bool) async throws ->PlaybackSelection? {
        let token=generation
        while nextOffset != nil || loading {
            try Task.checkCancellation()
            guard token==generation else {throw CancellationError()}
            if !loading {loadMore()}
            try await Task.sleep(for:.milliseconds(40))
            if error != nil {throw URLError(.cannotLoadFromNetwork)}
        }
        while tagsLoading {try await Task.sleep(for:.milliseconds(40));try Task.checkCancellation();guard token==generation else{throw CancellationError()}}
        try Task.checkCancellation()
        guard token==generation else{throw CancellationError()}
        guard let entry=OrderedVideoNavigation.adjacent(in:entries,currentID:previous.file.id,backward:backward) else{return nil}
        selection=entry.id
        return PlaybackSelection(directory:previous.directory,file:entry)
    }
    func hasNextPlayback(after previous:PlaybackSelection)->Bool {
        if nextOffset != nil || loading {return true}
        return OrderedVideoNavigation.adjacent(in:entries,currentID:previous.file.id,backward:false) != nil
    }
    func hasPreviousPlayback(before previous:PlaybackSelection)->Bool {
        return OrderedVideoNavigation.adjacent(in:entries,currentID:previous.file.id,backward:true) != nil
    }
    func loadMore() {
        guard !loading,let offset=nextOffset,let source else {return}
        loading=true;error=nil;let token=generation;let path=components
        let traceID=LifecycleDiagnostics.shared.nextID(),navigation=diagnosticNavigation
        let traceValues:[LifecycleField:Double]=[.scope:1,.request:Double(traceID),.navigation:Double(navigation),.generation:Double(token)]
        LifecycleDiagnostics.shared.record(.requestStart,traceValues)
        request=Task {
          LifecycleDiagnostics.shared.record(.taskEntered,traceValues.merging([.cancelled:Task.isCancelled ? 1:0]){_,new in new})
          defer {LifecycleDiagnostics.shared.record(.taskExited,traceValues.merging([.cancelled:Task.isCancelled ? 1:0]){_,new in new})}
          await LifecycleContext.$request.withValue(LifecycleRequestContext(navigation:navigation,request:traceID)) {
            do {
                try Task.checkCancellation()
                guard token==generation else {throw CancellationError()}
                let page:DirectoryPage
                var appliedOffset=offset
                var resolvedLocalTitle:String?
                if deleteFixtureEnabled {
                    var items = (1...101).compactMap { index -> FileEntry? in
                        let name = String(format: "測試 %03d.mp4", index)
                        return deletedFixtureEntries.contains(name) ? nil : FileEntry(name, .video)
                    }
                    if ProcessInfo.processInfo.arguments.contains("--name-divider-fit-fixture") {
                        items.append(FileEntry("測試 000 長檔名 Mixed-width playback sample 2026.mp4", .video))
                    }
                    if ProcessInfo.processInfo.arguments.contains("--smb-delete-folder-fixture") {
                        items.append(FileEntry("測試資料夾", .directory))
                    }
                    let entries = visibleSort.sorted(items)
                    let start = min(offset, entries.count), end = min(start + 100, entries.count)
                    page = DirectoryPage(entries: Array(entries[start..<end]), nextOffset: end < entries.count ? end : nil)
                } else if testing,ProcessInfo.processInfo.arguments.contains("--refresh-directory-fixture") {
                    let revision=refreshFixtureRevision
                    if revision>0 {try? await Task.sleep(for:.milliseconds(500))}
                    if revision==1 && ProcessInfo.processInfo.arguments.contains("--refresh-failure-fixture") {throw URLError(.networkConnectionLost)}
                    let items=revision==0 ? [FileEntry("舊檔.mp4",.video,byteSize:100),FileEntry("保留.mp4",.video,byteSize:200)] :
                        [FileEntry("新檔.mp4",.video,byteSize:300),FileEntry("保留.mp4",.video,byteSize:50)]
                    page=DirectoryPage(entries:sort.sorted(items))
                } else if syntheticAuthentication && !source.isDemo {
                    guard let secret=try credentials.load(for:source.credentialID ?? source.id),
                          secret == "synthetic-new" || (secret == "synthetic-old" && !ProcessInfo.processInfo.arguments.contains("--auth-expired")) else {throw SMBCredentialStore.Failure.unavailable}
                    page=DirectoryPage(entries:[FileEntry("合成登入成功",.directory)])
                } else if source.kind == .local {
                    let provider=try localProvider(source)
                    page=try await provider.page(at:DirectoryPath(path),offset:offset,sort:visibleSort)
                    resolvedLocalTitle=(try? await provider.displayName(at:DirectoryPath(path))) ?? path.last ?? source.name
                } else if !source.isFolderSource && path.isEmpty {
                    let names:[String]
                    if source.isDemo || testing {
                        if testing,ProcessInfo.processInfo.arguments.contains("--host-list-error") {throw URLError(.cannotLoadFromNetwork)}
                        names=["Videos","Movies"]
                    } else {
                        guard let secret=try credentials.load(for:source.credentialID ?? source.id) else{throw SMBCredentialStore.Failure.unavailable}
                        LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.listShares)
                        names=try await SMBShareEnumerator.shared.shares(server:source.server,username:source.username,password:secret)
                    }
                    page=DirectoryPage(entries:names.map{FileEntry($0,.directory)})
                } else if source.isDemo || (testing && ProcessInfo.processInfo.arguments.contains("--host-navigation-fixture")) {
                    page=try await DemoDirectoryProvider().page(at:DirectoryPath(mediaPath(path,source:source)),offset:offset,sort:sort.field == .tags ? DirectorySort():sort)
                } else {
                    if testing {throw SMBCredentialStore.Failure.unavailable}
                    let key=sessionKey(source.id,path),requestedSort=sort.field == .tags ? DirectorySort():sort
                    let stillCurrent:@MainActor @Sendable () ->Bool = { [self] in
                        guard !Task.isCancelled,token==generation,sourceID==source.id,components==path,
                              let latest=saved.sources.first(where:{$0.id==source.id}) else{return false}
                        return latest.kind==source.kind && latest.server==source.server && latest.share==source.share &&
                            latest.username==source.username && latest.credentialID==source.credentialID
                    }
                    guard stillCurrent() else {throw CancellationError()}
                    LifecycleDiagnostics.shared.record(.sessionLookup,traceValues)
                    let existing=sessions.existingSession(for:key)
                    LifecycleDiagnostics.shared.record(existing == nil ? .sessionCreateRequested:.sessionReused,traceValues)
                    // An offset belongs to the provider snapshot that produced the displayed rows.
                    let restartSnapshot=offset>0 && (listingSession == nil || existing !== listingSession)
                    let requestedOffset=restartSnapshot ? 0:offset
                    let result=try await sessions.readPage(key:key,offset:requestedOffset,isCurrent:stillCurrent,
                        makeInitial:{ [self] in
                            guard stillCurrent() else {throw CancellationError()}
                            guard let secret=try credentials.load(for:source.credentialID ?? source.id) else {throw SMBCredentialStore.Failure.unavailable}
                            LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.connect)
                            return try await SMBDirectoryProvider.connect(input:ConnectionInput(server:source.server,share:path.first ?? "",username:source.username),password:secret)
                        },makeRecovery:{ [self] in
                            guard stillCurrent() else {throw CancellationError()}
                            guard let secret=try credentials.load(for:source.credentialID ?? source.id) else {throw SMBCredentialStore.Failure.unavailable}
                            LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.connect)
                            return try await SMBDirectoryProvider.connectFreshForRecovery(input:ConnectionInput(server:source.server,share:path.first ?? "",username:source.username),password:secret)
                        },read:{ session,pageOffset in
                            guard stillCurrent() else {throw CancellationError()}
                            LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.listDirectory)
                            return try await session.page(at:DirectoryPath(mediaPath(path,source:source)),offset:pageOffset,sort:requestedSort)
                        },retire:{session in try await session.retireForDirectoryRecovery()},
                        shouldRecover:{ [self] error in
                            // Never retire a live borrowed media source. The one exception is
                            // its explicit already-drained playback retirement marker: finishing
                            // pagination for next/previous must not wait for playback dismissal.
                            SMBDirectoryProvider.recoveryDisposition(for:error).permitsDirectoryRecovery(playbackActive:playback != nil)
                        },onRecoveryStage:{ [self] stage in
                            let phase:Int
                            switch stage {
                            case .started:
                                phase=1
                                // These calls may finish later; session identity/revisions reject their results.
                                capabilityTask?.cancel();capabilityTask=nil;tagRevision += 1;tagTask?.cancel();tagsLoading=false
                                parentRequest?.cancel();parentLoading=false;parentEntries=[];parentOffset=belowShortcutRoot ? 0:nil;parentError=nil
                                sampledFolders.removeAll();bonjourAttempted.remove(source.id)
                            case .retired:phase=2
                            case .connected:phase=3
                            case .succeeded:phase=4
                            case .failed:phase=5
                            case .discarded:phase=6
                            }
                            LifecycleDiagnostics.shared.record(.recoveryStage,traceValues.merging([.operation:3,.phase:Double(phase)]){_,new in new})
                        })
                    guard stillCurrent() else {throw CancellationError()}
                    if restartSnapshot || result.restarted {entries=[];selection=nil;nextOffset=0;appliedOffset=0}
                    listingSession=result.session
                    if existing == nil || result.restarted {bonjourAttempted.remove(source.id);sampledFolders.removeAll()}
                    page=result.page
                }
                guard !Task.isCancelled,token==generation else {LifecycleDiagnostics.shared.record(.resultDiscarded,traceValues.merging([.outcome:Task.isCancelled ? 1:3]){_,new in new});return}
                if source.kind == .local {localFolderTitle=resolvedLocalTitle}
                var seen=Set(entries.map(\.id))
                entries += page.entries.filter {$0.isBrowserVisible && SavedLocations.validComponent($0.name) && seen.insert($0.id).inserted}
                nextOffset=page.nextOffset.flatMap {$0>appliedOffset ? $0:nil};loading=false
                LifecycleDiagnostics.shared.record(.resultApplied,traceValues.merging([.entryCount:Double(entries.count),.pageEntryCount:Double(page.entries.count),.listingRevision:Double(listingRevision)]){_,new in new})
                detectTagSupport()
                if tagsNeeded,!editing,!tagsPaused {
                    tagSortMessage=VistaL10n.text("正在列出資料夾：%@ 項" , String(describing: entries.count))
                    if nextOffset != nil {
                        loadMore()
                    } else {loadTags()}
                } else if tagsNeeded {loadTags()}
                if belowShortcutRoot && parentEntries.isEmpty && parentOffset == 0 {loadParent()}
            } catch {
                LifecycleDiagnostics.shared.record(.requestError,traceValues.merging(SMBDirectoryProvider.diagnosticFailure(for:error).fields){_,new in new})
                guard !Task.isCancelled,token==generation else {LifecycleDiagnostics.shared.record(.resultDiscarded,traceValues.merging([.outcome:Task.isCancelled ? 1:3]){_,new in new});return}
                if error is CancellationError {loading=false;return}
                loading=false;self.error=source.kind == .local ? VistaL10n.text("無法讀取本機資料夾；請在編輯模式重新授權，或確認檔案已下載。"):path.isEmpty && !source.isFolderSource ? VistaL10n.text("無法列出分享；可手動指定已知分享，或確認帳號權限。"):source.isDemo ? VistaL10n.text("無法讀取此示範資料夾。") : VistaL10n.text("無法開啟資料夾。請確認伺服器、網路及登入資訊。")
                if source.kind == .smb {
                    switch SMBDirectoryProvider.recoveryDisposition(for:error) {
                    case .permissionDenied:self.error=VistaL10n.text("沒有讀取此資料夾的權限。")
                    case .authenticationRequired:self.error=VistaL10n.text("登入資訊已失效，請重新登入。")
                    case .notFound:self.error=VistaL10n.text("此資料夾已不存在，請返回上層。")
                    default:break
                    }
                }
                if belowShortcutRoot && parentOffset == 0 {loadParent()}
            }
          }
        }
        LifecycleDiagnostics.shared.record(.taskCreated,traceValues)
    }
    func loadTags() {
        tagRevision += 1;tagTask?.cancel();tagsLoading=false
        guard tagsNeeded,!editing,!tagsPaused,let source,!isHostRoot else{return}
        if nextOffset != nil {if !loading {loadMore()};return}
        let token=generation,path=components,revision=tagRevision
        let pending=entries.filter {if case .notLoaded=$0.finderTags{return true};if case .loading=$0.finderTags{return true};return false}
        guard !pending.isEmpty else {finishTagSort();return}
        tagProgress=entries.count-pending.count
        tagSortMessage=VistaL10n.text("正在讀取標籤")
        tagsLoading=true
        tagTask=Task {
            defer {saveFinderTagHistory(for:source.id)}
            var working=entries
            let indices=Dictionary(uniqueKeysWithValues:working.enumerated().map{($0.element.id,$0.offset)})
            for (position,entry) in pending.enumerated() {
                guard !Task.isCancelled,token==generation,revision==tagRevision,tagsNeeded else{return}
                guard let index=indices[entry.id] else{continue}
                let state:FinderTagState
                if source.kind == .local {
                    do {state=try await localProvider(source).tags(at:DirectoryPath(path+[entry.name]))}
                    catch {if Task.isCancelled{return};state = .failed}
                } else if source.isDemo || testing {
                    do {try await Task.sleep(for:.milliseconds(testing && ProcessInfo.processInfo.arguments.contains("--full-tags-fixture") ? 1:5))}catch{return}
                    let colors=[6,7,5,2,4,3,1,0]
                    let value=entry.name.utf8.reduce(0){($0+Int($1))%12}
                    if testing && ProcessInfo.processInfo.arguments.contains("--missing-tags-fixture") {state = .unavailable}
                    else if testing && ProcessInfo.processInfo.arguments.contains("--refresh-directory-fixture") {
                        let name=entry.name == "保留.mp4" ? (refreshFixtureRevision == 0 ? "Zulu":"Alpha") : "Middle"
                        state = .loaded([FinderTag(name:name,color:0)])
                    } else if path.last == "標籤示範" {
                        switch entry.name.first {
                        case "A":state = .loaded([FinderTag(name:"Yellow",color:4)])
                        case "B":state = .loaded([FinderTag(name:"Orange",color:6),FinderTag(name:"旅行",color:2),FinderTag(name:"Yellow",color:4)])
                        case "C":state = .loaded([FinderTag(name:"Orange",color:6)])
                        case "D":state = .loaded([FinderTag(name:"👩🏽‍💻工作",color:0)])
                        case "E":state = .loaded([])
                        case "F":state = .unavailable
                        case "G":state = .unsupported
                        case "H":state = .denied
                        case "I":state = .invalid
                        case "K":state = .loaded([FinderTag(name:"旅行",color:0),FinderTag(name:"旅遊",color:0)])
                        case "L":state = .loaded([FinderTag(name:"Orange",color:6),FinderTag(name:"Office",color:6)])
                        default:state = .failed
                        }
                    } else if testing && ProcessInfo.processInfo.arguments.contains("--full-tags-fixture") {
                        state = .loaded([FinderTag(name:String(format:"Tag %04d",5000-(Int(entry.name.split(separator:" ").last?.split(separator:".").first.map(String.init) ?? "") ?? 0)),color:0)])
                    } else {switch value {
                    case 8:state = .loaded([])
                    case 9:state = .unsupported
                    case 10:state = .denied
                    case 11:state = .invalid
                    default:state = .loaded([FinderTag(name:"合成標籤",color:colors[value]),FinderTag(name:"合成第二標籤",color:4)])
                    }}
                } else if let session=sessions.existingSession(for:sessionKey(source.id,path)) {
                    do {state=try await session.tags(at:DirectoryPath(mediaPath(path,source:source)+[entry.name]))}
                    catch {if Task.isCancelled{return};state = .failed}
                    guard sessions.containsSession(session,for:sessionKey(source.id,path)) else{return}
                } else {state = .failed}
                guard !Task.isCancelled,token==generation,revision==tagRevision,tagsNeeded else{return}
                working[index].finderTags=state
                rememberFinderTags(state,source:source)
                if source.kind == .smb,TagSupportEvidence.tags(state),
                   let savedIndex=saved.sources.firstIndex(where:{$0.id==source.id}),
                   saved.sources[savedIndex].tagEvidenceEndpoint != TagSupportEvidence.endpoint(source.server) {
                    saved.sources[savedIndex].tagEvidenceEndpoint=TagSupportEvidence.endpoint(source.server);persist()
                }
                if (position+1)%32==0 || position==pending.count-1 {
                    saveFinderTagHistory(for:source.id)
                    entries=working;tagProgress=entries.count-pending.count+position+1
                }
            }
            guard !Task.isCancelled,token==generation,revision==tagRevision else{return}
            tagsLoading=false
            finishTagSort()
        }
    }
    private func finishTagSort() {
        guard nextOffset==nil else{return}
        // A transient metadata failure gets the same fresh listing as the menu action.
        // Keep the budget spent until navigation or an explicit refresh starts a new cycle.
        if tagsNeeded,!editing,!tagsPaused,!automaticTagRefreshAttempted,
           entries.contains(where:{$0.finderTags == .failed}) {
            refreshDirectory(recoveringTags:true)
            return
        }
        tagUnresolved=entries.filter{!$0.finderTags.isResolvedForSorting}.count
        let unavailable=entries.filter{$0.finderTags == .unavailable}.count
        let suffix=unavailable>0 ? VistaL10n.text("；%@ 項未提供標籤" , String(describing: unavailable)):""
        if tagUnresolved==0 {
            if sort.field == .tags {entries=sort.sorted(entries)}
            tagSortMessage=nil
        } else {
            let groups=Dictionary(grouping:entries.filter{!$0.finderTags.isResolvedForSorting},by:{$0.finderTags.label})
            let detail=groups.keys.sorted().map{"\($0) \(groups[$0]!.count)"}.joined(separator:VistaL10n.text("、"))
            tagSortMessage=VistaL10n.text("%@ 項未完成（%@）" , String(describing: tagUnresolved), String(describing: detail))+suffix
        }
    }
    func refreshTags() {refreshTags(retryOnly:false)}
    func retryTags() {
        guard tagsNeeded,!loading,!tagsLoading else{return}
        refreshDirectory()
    }
    private func refreshTags(retryOnly:Bool) {
        guard tagsNeeded,let source else{return}
        tagsPaused=false
        tagRevision += 1;tagTask?.cancel();tagsLoading=false
        let revision=tagRevision
        let token=generation,session=sessions.existingSession(for:sessionKey(source.id,components))
        tagTask=Task {
            if let session {await session.clearTagCache()}
            guard !Task.isCancelled,token==generation,revision==tagRevision,tagsNeeded else{return}
            for i in entries.indices where !retryOnly || !entries[i].finderTags.isResolvedForSorting {entries[i].finderTags = .notLoaded}
            tagTask=nil;loadTags()
        }
    }
    func tagsVisibilityChanged() {
        refreshTagSort=false
        if tagsVisible {tagsPaused=false;loadTags()}else {tagRevision += 1;tagTask?.cancel();tagsLoading=false;tagSortMessage=nil}
    }
    func loadParent() {
        guard belowShortcutRoot,!parentLoading,let offset=parentOffset,let source else {return}
        let token=generation,path=Array(components.dropLast())
        parentLoading=true;parentError=nil
        let traceID=LifecycleDiagnostics.shared.nextID(),navigation=diagnosticNavigation
        let traceValues:[LifecycleField:Double]=[.scope:2,.request:Double(traceID),.navigation:Double(navigation),.generation:Double(token)]
        LifecycleDiagnostics.shared.record(.requestStart,traceValues)
        parentRequest=Task {
          LifecycleDiagnostics.shared.record(.taskEntered,traceValues.merging([.cancelled:Task.isCancelled ? 1:0]){_,new in new})
          defer {LifecycleDiagnostics.shared.record(.taskExited,traceValues.merging([.cancelled:Task.isCancelled ? 1:0]){_,new in new})}
          await LifecycleContext.$request.withValue(LifecycleRequestContext(navigation:navigation,request:traceID)) {
            do {
                try Task.checkCancellation()
                guard token==generation else {throw CancellationError()}
                let page:DirectoryPage
                if source.kind == .local {page=try await localProvider(source).page(at:DirectoryPath(path),offset:offset,sort:visibleSort)}
                else if source.isDemo || (testing && ProcessInfo.processInfo.arguments.contains("--host-navigation-fixture")) {page=try await DemoDirectoryProvider().page(at:DirectoryPath(mediaPath(path,source:source)),offset:offset,sort:sort.field == .tags ? DirectorySort():sort)}
                else {
                    LifecycleDiagnostics.shared.record(.sessionLookup,traceValues)
                    guard let session=sessions.existingSession(for:sessionKey(source.id,path)) else {throw SMBCredentialStore.Failure.unavailable}
                    LifecycleDiagnostics.shared.record(.sessionReused,traceValues)
                    LifecycleDiagnostics.shared.providerBoundary(.willCall,operation:.listDirectory)
                    page=try await session.page(at:DirectoryPath(mediaPath(path,source:source)),offset:offset,sort:sort.field == .tags ? DirectorySort():sort)
                    guard sessions.containsSession(session,for:sessionKey(source.id,path)) else{throw CancellationError()}
                }
                guard !Task.isCancelled,token==generation,!editing else{LifecycleDiagnostics.shared.record(.resultDiscarded,traceValues.merging([.outcome:Task.isCancelled ? 1:token != generation ? 3:4]){_,new in new});return}
                var seen=Set(parentEntries.map(\.id))
                parentEntries += page.entries.filter {$0.kind == .directory && !$0.isHidden && SavedLocations.validComponent($0.name) && seen.insert($0.id).inserted}
                parentOffset=page.nextOffset.flatMap {$0>offset ? $0:nil};parentLoading=false
                LifecycleDiagnostics.shared.record(.resultApplied,traceValues)
            } catch {
                LifecycleDiagnostics.shared.record(.requestError,traceValues.merging(SMBDirectoryProvider.diagnosticFailure(for:error).fields){_,new in new})
                guard !Task.isCancelled,token==generation,!editing else{LifecycleDiagnostics.shared.record(.resultDiscarded,traceValues.merging([.outcome:Task.isCancelled ? 1:token != generation ? 3:4]){_,new in new});return}
                parentLoading=false;parentError=VistaL10n.text("無法讀取上層資料夾。")
            }
          }
        }
        LifecycleDiagnostics.shared.record(.taskCreated,traceValues)
    }
    func openParent(_ entry:FileEntry) {
        guard belowShortcutRoot,entry.kind == .directory,parentEntries.contains(entry),let sourceID else{return}
        browse(source:sourceID,path:Array(components.dropLast())+[entry.name])
    }
    func insertShortcut(_ id:UUID,at index:Int) {

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
        let inputProbeFrom=saved.shortcuts.firstIndex(where:{$0.id==id}).map{$0+1} ?? 0
        var inputProbeOutcome:ShortcutInputMemoryProbe.OrderOutcome = editing ? .storageUnavailable:.notEditing
        defer {ShortcutInputMemoryProbe.shared.order(id:id,outcome:inputProbeOutcome,from:inputProbeFrom,requested:index+1,applied:saved.shortcuts.firstIndex(where:{$0.id==id}).map{$0+1} ?? 0)}
#endif
// INPUT_PROBE_END
        guard editing,storageHealthy else{return}
        var candidate=saved;candidate.insertShortcut(id,at:index)
        do {try store.save(candidate);saved=candidate
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
inputProbeOutcome = inputProbeFrom == (saved.shortcuts.firstIndex(where:{$0.id==id}).map{$0+1} ?? 0) ? .savedUnchanged:.savedChanged
#endif
// INPUT_PROBE_END
}
        catch {
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
inputProbeOutcome = .saveFailed
#endif
// INPUT_PROBE_END
notice=VistaL10n.text("無法保存捷徑順序；原順序保留。")}
    }
    func reorder(_ id:UUID,to target:UUID) {guard editing else{return};saved.reorderShortcut(id,to:target);persist()}
    func addShortcut() {
        guard editing,let source,!isHostRoot,!loading,error==nil,!alreadySaved else {return}
        let name=source.kind == .local ? (localFolderTitle ?? components.last ?? source.name) : (components.last ?? source.share.nonempty ?? source.name)
        saved.shortcuts.append(FolderShortcut(sourceID:source.id,components:components,name:name));persist()
    }
    func renameLocalSource(_ id:UUID,to name:String) {
        guard editing,storageHealthy else {notice=VistaL10n.text("無法保存設定；原名稱保留。");return}
        do {
            let candidate=try saved.renamingLocalSource(id,to:name)
            try store.save(candidate);saved=candidate;notice=nil
        } catch {notice=VistaL10n.text("無法保存顯示名稱，原名稱保留。")}
    }
    func rename(_ id:UUID,to name:String) {
        guard editing,SavedLocations.validName(name),let index=saved.shortcuts.firstIndex(where:{$0.id==id}) else {return}
        var candidate=saved;candidate.shortcuts[index].name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        do {try store.save(candidate);saved=candidate} catch {notice=VistaL10n.text("無法保存捷徑名稱；原名稱保留。")}
    }
    func remove(_ id:UUID) {
        guard editing else {return}
        saved.shortcuts.removeAll {$0.id==id};if saved.lastShortcutID==id {saved.lastShortcutID=nil};persist()
    }
    func move(_ id:UUID,by delta:Int) {guard editing else{return};saved.moveShortcut(id,by:delta);persist()}
    func beginConnection(_ existing:SavedSource?=nil,reauthenticate:Bool=false) {
        reauthenticating=reauthenticate
        returnAfterAuthentication=reauthenticate && !editing
        offerFallbackAuthentication=false;fallbackAuthentication=false;manualShare=""
        cancelListing(); connectionTask?.cancel(); connecting=false
        if !editing {normalContext=sourceID.map{($0,components,shortcutID)};editing=true}
        showingConnection=true;connectionSourceID=existing?.id;server=existing?.server ?? ""
        username=existing?.username ?? "";connectionName=existing?.name ?? "";password="";error=nil;notice=nil
        draftShowsSMBDeleteOption = existing?.showsSMBDeleteOption == true
    }
    func connect() {
        let input=ConnectionInput(server:server,share:fallbackAuthentication ? manualShare:"IPC$",username:username)
        guard input.isValid,!connecting else {error=VistaL10n.text("請填寫主機名稱或 IPv4 與使用者名稱；使用替代驗證時需填寫已知分享。");return}
        let id=connectionSourceID ?? UUID(),secret=password
        let name=connectionName.trimmingCharacters(in:.whitespacesAndNewlines).nonempty ?? input.server
        guard SavedLocations.validName(name) else {error=VistaL10n.text("連線名稱太長或含無效字元。");return}
        guard storageHealthy else {error=VistaL10n.text("無法保存設定；請先處理設定讀取問題。");return}
        let showsDelete = draftShowsSMBDeleteOption
        if let existing=saved.sources.first(where:{$0.id==connectionSourceID}),input.username==existing.username,secret.isEmpty,!reauthenticating {
            var candidate=saved
            if let index=candidate.sources.firstIndex(where:{$0.id==id}) {
                candidate.sources[index].name=name
                candidate.sources[index].showsSMBDeleteOption=showsDelete ? true : nil
                if name != existing.name { candidate.sources[index].tagPolicy=nil }
            }
            do {
                try store.save(candidate);saved=candidate;showingConnection=false;error=nil
                if name != existing.name {
                    sampledFolders.removeAll();bonjourAttempted.remove(id)
                    if sourceID==id {tagsVisibilityChanged();detectTagSupport()}
                }
            }
            catch {self.error=VistaL10n.text("無法保存設定，原設定保留。")}
            return
        }
        if testing && !syntheticAuthentication {error=VistaL10n.text("測試連線未通過，原設定保留。");offerFallbackAuthentication=true;return}
        password="";connecting=true;error=nil
        connectionTask=Task {
            do {
                if syntheticAuthentication {
                    guard secret == "synthetic-new" else {throw SMBCredentialStore.Failure.unavailable}
                } else {
                    let session=try await SMBDirectoryProvider.connect(input:input,password:secret)
                    await session.disconnect()
                }
                guard !Task.isCancelled,editing,showingConnection else{return}
                let oldSource=saved.sources.first {$0.id==id}
                let credentialID=UUID()
                var source=SavedSource(id:id,kind:.smb,name:name,server:input.server.trimmingCharacters(in:.whitespacesAndNewlines),share:"",username:input.username)
                source.credentialID=credentialID
                source.showsSMBDeleteOption=showsDelete ? true : nil
                if let oldSource,TagSupportEvidence.endpoint(oldSource.server)==TagSupportEvidence.endpoint(source.server) {
                    source.tagEvidenceEndpoint=oldSource.tagEvidenceEndpoint
                }
                sampledFolders.removeAll();bonjourAttempted.remove(id)
                var candidate=saved
                if let index=candidate.sources.firstIndex(where:{$0.id==id}) {candidate.sources[index]=source}else{candidate.sources.append(source)}
                do {
                    try credentials.save(secret,for:credentialID)
                    try store.save(candidate)
                } catch {
                    try? credentials.remove(for:credentialID)
                    connecting=false
                    self.error=VistaL10n.text("無法安全保存連線設定與密碼；原設定保留，請重試。")
                    return
                }
                saved=candidate
                let keys=sessions.keys.filter{$0.hasPrefix(id.uuidString+"/")}
                for key in keys {if let old=sessions.removeSession(for:key) {Task {await old.disconnect()}}}
                var cleanupNotice:String?
                if let oldSource {
                    do {try credentials.remove(for:oldSource.credentialID ?? oldSource.id)}
                    catch {cleanupNotice=VistaL10n.text("新登入已保存；舊登入資訊未能清理。")}
                }
                connecting=false;showingConnection=false
                if returnAfterAuthentication,let previous=normalContext,previous.0==id {
                    editing=false;shortcutID=previous.2;browse(source:id,path:previous.1)
                } else {browse(source:id,path:[])}
                reauthenticating=false;notice=cleanupNotice
            } catch {
                guard !Task.isCancelled else {return}
                connecting=false;offerFallbackAuthentication=true;self.error=VistaL10n.text("無法驗證主機登入。請確認帳密與網路；若伺服器限制 IPC$，可改用已知分享驗證。")
            }
        }
    }
    func sourceShortcutCount(_ id:UUID)->Int {saved.shortcuts.filter{$0.sourceID==id}.count}
    func removeSource(_ requested:SavedSource,including shortcuts:Set<UUID>) {
        guard editing,let source=saved.sources.first(where:{$0.id==requested.id && !$0.isDemo}),storageHealthy else{return}
        do {
            let candidate=try saved.removingSource(source.id,includingShortcutIDs:shortcuts)
            try store.save(candidate)
            do {if source.kind == .smb {try credentials.remove(for:source.credentialID ?? source.id)}}
            catch {try store.save(saved);throw error}
            saved=candidate;localProviders[source.id]=nil;localTagEvidence.remove(source.id)
            if normalContext?.0==source.id {normalContext=nil}
            connectionTask?.cancel();connecting=false;password="";showingConnection=false
            if sourceID==source.id {cancelListing();sourceID=nil;shortcutID=nil;components=[];entries=[];parentEntries=[];normalContext=nil}
            for key in sessions.keys.filter({$0.hasPrefix(source.id.uuidString+"/")}) {if let session=sessions.removeSession(for:key){Task {await session.disconnect()}}}
            notice=nil
            #if DEBUG
            if syntheticAuthentication {notice=(try credentials.load(for:source.credentialID ?? source.id)) == nil ? "合成憑證已清除":"合成憑證清除失敗"}
            #endif
        } catch {notice=VistaL10n.text("無法完整移除連線與登入資訊，請重試。")}
    }
    func cancelConnection() {connectionTask?.cancel();connecting=false;password="";showingConnection=false;error=nil}
    private func persist() {
        guard storageHealthy else {notice=VistaL10n.text("設定無法保存；原資料保留。");return}
        do {try store.save(saved)}catch{notice=VistaL10n.text("無法保存變更；重新開啟可能恢復先前設定。")}
    }
}
private extension String {var nonempty:String? {isEmpty ? nil:self}}

struct BrowserPlayback:Identifiable {
    let id:UUID
    let selection:PlaybackSelection
    let source:any MediaByteSource
    let sourceFactory:(@MainActor (MediaFile) throws -> any MediaByteSource)?
    let isDemo:Bool
    let preferenceSource:VRPreferenceSource
}

struct ShortcutBrowserView: View {
    @Environment(\.scenePhase) private var diagnosticScenePhase
    @ScaledMetric(relativeTo:.body) private var dateColumnWidth:CGFloat=220
    @ScaledMetric(relativeTo:.body) private var sizeColumnWidth:CGFloat=120
    @State private var customWidths:[DirectorySort.Field:CGFloat]=[:]
    @State private var pendingFileDeletion: ShortcutBrowserModel.FileDeletion?
    private struct SwipeRowKey:Equatable {
        let source:UUID
        let path:[String]
        let entry:String
    }
    @State private var revealedDeleteRow:SwipeRowKey?
    @State private var discovery=SMBDiscovery()
    @State private var browsingNetwork=false
    @State private var removingSource:SavedSource?
    @State private var selectingLocalFolder=false
    @State private var showingAbout=false
    @State private var localReauthorizationID:UUID?
    @FocusState private var connectionFocus:ConnectionField?
    private enum ConnectionField {case username}
    @State private var shortcutFrames:[UUID:CGRect]=[:]
    @State private var shortcutInsertion:(id:UUID,index:Int)?
    @State private var shortcutDrag:(id:UUID,point:CGPoint)?
    @State private var autoTicks=0
    @State private var lastDrop = -1
    @State private var sidebarPosition=ScrollPosition(y:0)
    @State private var sidebarViewport=CGSize.zero
    @State private var sidebarGeometry=CGSize.zero // width stores offset; height stores content height
    @State private var model:ShortcutBrowserModel
    init() {
        #if DEBUG
        let args=ProcessInfo.processInfo.arguments
        let initial=ShortcutBrowserModel(testFixture:args.contains("--shortcut-ui-tests"),resetFixture:args.contains("--reset-shortcut-fixture"))
        if args.contains("--shortcut-ui-tests") && args.contains("--review-edit-sources") {initial.editing=true}
        if args.contains("--shortcut-ui-tests") && args.contains("--long-shortcuts") {
            initial.saved = .emptyPrototype
            initial.saved.shortcuts=(1...40).map{FolderShortcut(sourceID:initial.saved.sources[0].id,components:[VistaL10n.text("影片")],name:String(format:"Folder %02d",$0))}
            initial.editing=true
        }
        if args.contains("--shortcut-ui-tests") && args.contains("--columns-preview") {
            initial.saved = .emptyPrototype
            if args.contains("--finder-tag-write-fixture") {
                // Keep the same synthetic source when a UI test restarts the app.
                initial.saved.sources[0].id=UUID(uuidString:"6486C169-DA5D-4169-A560-B1FD288B759C")!
            }
            let shortcut=FolderShortcut(sourceID:initial.saved.sources[0].id,components:["影片","電影","科幻"],name:"科幻")
            initial.saved.shortcuts=[shortcut];initial.saved.lastShortcutID=shortcut.id;initial.showCreated=true
            if ProcessInfo.processInfo.arguments.contains("--tags-preview") {
                let tagShortcut=FolderShortcut(sourceID:initial.saved.sources[0].id,components:[args.contains("--auto-tags-navigation") ? "影片":args.contains("--full-tags-fixture") ? "大量影片":"標籤示範"],name:"標籤示範")
                initial.saved.shortcuts=[tagShortcut];initial.saved.lastShortcutID=tagShortcut.id
                initial.showCreated=false;initial.showModified=false;initial.showSize=false;initial.showTags=true
            }
        }
        if args.contains("--review-host-settings"),!args.contains("--shortcut-ui-tests"),
           let source=initial.saved.sources.first(where:{$0.id==initial.saved.shortcuts.first(where:{$0.id==initial.saved.lastShortcutID})?.sourceID && $0.kind == .smb}) ?? initial.saved.sources.first(where:{$0.kind == .smb}) {
            initial.beginConnection(source)
        }
        if args.contains("--shortcut-ui-tests"),args.contains("--legacy-tag-preferences") {
            initial.showTags=true;initial.sort=DirectorySort(field:.tags,ascending:false)
        }
        _model=State(initialValue:initial)
        #else
        _model=State(initialValue:ShortcutBrowserModel())
        #endif
    }
    private var directImmersivePlayback:Bool {
        #if DEBUG
        return !ProcessInfo.processInfo.arguments.contains("--flat-preview-test")
        #else
        return true
        #endif
    }
    var body:some View {
        HStack(spacing:0) {
            sidebar.frame(width:300).disabled(removingSource != nil)
            Divider()
            VStack(spacing:0) {
                if model.showingConnection { connectionForm }
                else { directory }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }.frame(minWidth:880,minHeight:620)
        .disabled(model.deletingFile)
        .alert(VistaL10n.text("從伺服器刪除檔案？"),
               isPresented: Binding(get:{pendingFileDeletion != nil},set:{if !$0 {pendingFileDeletion = nil}}),
               presenting: pendingFileDeletion) { target in
            Button(VistaL10n.text("取消"), role:.cancel) { pendingFileDeletion = nil }
            Button(VistaL10n.text("刪除"), role:.destructive) { model.deleteFile(target) }
                .accessibilityIdentifier("confirmDeleteSMBFile")
        } message: { target in
            Text(VistaL10n.text("「%@」將從伺服器刪除，可能無法復原。", target.entry.name))
        }
        .opacity(model.playback == nil ? 1:0)
        .allowsHitTesting(model.playback == nil).accessibilityHidden(model.playback != nil)
        .overlay {
            if let playback=model.playback {
                PlaybackView(selection:playback.selection,source:playback.source,sourceFactory:playback.sourceFactory,isDemo:playback.isDemo,
                             preferenceSource:playback.preferenceSource,directImmersive:directImmersivePlayback,nextFile:model.nextPlayback,hasNext:model.hasNextPlayback,
                             previousFile:model.previousPlayback,hasPrevious:model.hasPreviousPlayback) {model.playback=nil}
                    .id(playback.id)
            }
        }
        .sheet(isPresented:$showingAbout) { VistaAboutView(version:appVersionText) }
        .sheet(item:$removingSource) { source in
            removalConfirmation(source)
                .presentationSizing(.fitted)
        }
        .fileImporter(isPresented:$selectingLocalFolder,allowedContentTypes:[.folder],allowsMultipleSelection:false) { result in
            if case .success(let urls)=result,let url=urls.first {model.importLocalFolder(url,replacing:localReauthorizationID)}
            else if case .failure(let error)=result,(error as NSError).code != NSUserCancelledError {model.notice=VistaL10n.text("無法開啟資料夾選擇器，請重試。")}
            localReauthorizationID=nil
        }
        .onGeometryChange(for:CGSize.self) {$0.size} action:{BrowserWindowPreferences.save($0)}
        .task{
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") && ProcessInfo.processInfo.arguments.contains("--narrow-tags") {customWidths[.tags]=100}
            #endif
            model.start()
        }
        .onChange(of:model.showingConnection){_,showing in if !showing {discovery.stop();browsingNetwork=false}}
        .onChange(of:model.connectionSourceID){_,_ in discovery.stop();browsingNetwork=false}
        .onChange(of:discovery.selected?.1){_,host in
            guard let host,let chosen=discovery.selected,model.showingConnection,model.connectionSourceID==nil else{return}
            model.server=host;model.connectionName=chosen.0
            discovery.stop();browsingNetwork=false;connectionFocus = .username
        }
        .onAppear{LifecycleDiagnostics.shared.record(.viewAppear,[.scope:1])}
        .onChange(of:diagnosticScenePhase,initial:true){old,new in LifecycleDiagnostics.shared.record(.scenePhase,[.scope:1,.previousPhase:old.diagnosticValue,.phase:new.diagnosticValue])}
        .onDisappear{LifecycleDiagnostics.shared.record(.viewDisappear,[.scope:1]);discovery.stop()}
        #if DEBUG
        .onChange(of:model.entries.count) {
            if ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") && ProcessInfo.processInfo.arguments.contains("--fit-columns-preview") {
                for field in visibleColumns {fit(field)}
            }
        }
        #endif
    }
    private func removalConfirmation(_ source:SavedSource)->some View {
        let affected=model.saved.shortcuts.filter{$0.sourceID==source.id}
        return VStack(alignment:.leading,spacing:18) {
            Text(VistaL10n.text("移除 %@？" , String(describing: source.name))).font(.title2.bold())
            Text(source.kind == .local ? VistaL10n.text("只移除 Vista 保存的資料夾授權及下列捷徑，不會刪除檔案。"):VistaL10n.text("只移除 Vista 保存的連線、登入資訊及下列捷徑，不會刪除伺服器檔案。")).foregroundStyle(.secondary)
            if affected.isEmpty {
                Text(VistaL10n.text("沒有捷徑指向此來源。")).foregroundStyle(.secondary)
            } else {
                Text(VistaL10n.text("受影響的捷徑（%@）" , String(describing: affected.count))).font(.headline)
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:14) {
                        ForEach(affected) {item in
                            VStack(alignment:.leading,spacing:4) {
                                Text(item.name).accessibilityIdentifier("affectedShortcut-\(item.name)")
                                Text("/"+item.components.joined(separator:"/")).font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                    }
                }
                .frame(height:min(CGFloat(affected.count)*62,280))
                .accessibilityIdentifier("sourceRemovalShortcuts")
            }
            HStack(spacing:16) {
                Spacer(minLength:0)
                Button(VistaL10n.text("取消")){removingSource=nil}
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancelSourceRemoval")
                Button(affected.isEmpty ? VistaL10n.text("移除"):VistaL10n.text("一併移除"),role:.destructive) {
                    model.removeSource(source,including:Set(affected.map(\.id)));removingSource=nil
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("confirmSourceRemoval")
            }
        }
        .padding(32)
        .frame(width:560)
        .accessibilityIdentifier("sourceRemovalConfirmation")
    }
    private var appVersionText:String {
        let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "?"
        let build=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "?"
        return "\(version) (\(build))"
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text("Vista").font(.title2.bold())
                }
                Spacer()
                if model.belowShortcutRoot {
                    Button("Home",systemImage:"house",action:model.home).labelStyle(.iconOnly).accessibilityIdentifier("shortcutHome")
                } else if model.editing {
                    Button(VistaL10n.text("完成"),action:model.toggleEditing)
                        .accessibilityIdentifier("editShortcuts")
                } else {
                    Button(VistaL10n.text("編輯"),systemImage:"gearshape",action:model.toggleEditing)
                        .labelStyle(.iconOnly).accessibilityIdentifier("editShortcuts")
                }
            }.padding(22)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if model.editing {
                        Text(VistaL10n.text("來源")).font(.caption).foregroundStyle(.secondary)
                        ForEach(model.saved.sources.sorted { ($0.isFolderSource ? 0:1) < ($1.isFolderSource ? 0:1) }) {source in
                            HStack(spacing:4) {
                            if source.kind == .local {
                                LocalSourceNameRow(source:source,selected:model.sourceID==source.id && !model.showingConnection,browse:{model.selectSource(source)},rename:{model.renameLocalSource(source.id,to:$0)})
                            } else {
                            Button {model.selectSource(source)} label:{
                                Label(source.name,systemImage:source.isFolderSource ? "internaldrive":"externaldrive.connected.to.line.below")
                                    .frame(maxWidth:.infinity,alignment:.leading).padding(10)
                                    .background(model.sourceID==source.id && !model.showingConnection ? BrowserBluePalette.selection.opacity(BrowserBluePalette.enabled ? 0.28:0.16):.clear,in:Capsule())
                                    .padding(2)
                                    .contentShape(.interaction,Capsule()).contentShape(.hoverEffect,Capsule())
                            }.buttonStyle(ColumnHeaderButtonStyle())
                                .accessibilityIdentifier(source.kind == .demoLocal ? "localDemoSource":source.kind == .demoSMB ? "smbDemoSource":source.kind == .local ? "savedLocalSource":"savedSMBSource")
                            }
                            if source.kind == .local {
                                Menu {
                                    Button(VistaL10n.text("重新授權資料夾")) {localReauthorizationID=source.id;selectingLocalFolder=true}
                                    Button(VistaL10n.text("移除"),role:.destructive) {removingSource=source}
                                } label:{Image(systemName:"ellipsis")}
                                .accessibilityLabel(VistaL10n.text("設定 %@" , String(describing: source.name))).accessibilityIdentifier("localSourceSettings")
                            }
                            if source.kind == .smb {
                                Button {model.beginConnection(source)} label:{Image(systemName:"slider.horizontal.3")}
                                    .buttonStyle(.plain).padding(8).accessibilityLabel(VistaL10n.text("設定 %@" , String(describing: source.name))).accessibilityIdentifier("sourceSettings-\(source.name)")

                            }
                            }
                        }
                        Button(VistaL10n.text("授權本機資料夾"),systemImage:"folder.badge.plus") {localReauthorizationID=nil;selectingLocalFolder=true}
                            .accessibilityIdentifier("chooseLocalFolder").padding(.vertical,6)
                        if !model.saved.sources.contains(where:{$0.kind == .local}) {
                            Text(VistaL10n.text("首次選取並授權後，即可在 Vista 內瀏覽及加入捷徑。")).font(.caption).foregroundStyle(.secondary)
                        }
                        Button(VistaL10n.text("連接 SMB"),systemImage:"plus.circle") {model.beginConnection()}
                            .accessibilityIdentifier("connectSMB").padding(.vertical,6)
                        Divider().padding(.vertical,8)
                        Text(VistaL10n.text("已保存的捷徑")).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.belowShortcutRoot { parentListing }
                    else {
                    if model.saved.shortcuts.isEmpty {
                        Text(model.editing ? VistaL10n.text("尚未加入資料夾"):VistaL10n.text("尚無捷徑")).foregroundStyle(.secondary).padding(.vertical,12)
                    }
                    ForEach(Array(model.saved.shortcuts.enumerated()),id:\.element.id) {index,item in
                        if model.editing {
                            ShortcutEditRow(item:item,rename:{model.rename(item.id,to:$0)},remove:{model.remove(item.id)},preview:{point in

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
                                ShortcutInputMemoryProbe.shared.input(.changed,id:item.id,ordinal:index+1,point:point,rect:shortcutFrames[item.id],viewport:sidebarViewport,offset:sidebarGeometry.width,contentHeight:sidebarGeometry.height,about:showingAbout,removing:removingSource != nil,playback:model.playback != nil)
#endif
// INPUT_PROBE_END
                                shortcutDrag=(item.id,point);refreshShortcutInsertion()
                            },move:{point in

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
                                ShortcutInputMemoryProbe.shared.input(.ended,id:item.id,ordinal:index+1,point:point,rect:shortcutFrames[item.id],viewport:sidebarViewport,offset:sidebarGeometry.width,contentHeight:sidebarGeometry.height,about:showingAbout,removing:removingSource != nil,playback:model.playback != nil)
#endif
// INPUT_PROBE_END
                                shortcutDrag=(item.id,point);refreshShortcutInsertion()

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
if shortcutInsertion == nil {ShortcutInputMemoryProbe.shared.order(id:item.id,outcome:.noInsertion,from:index+1,requested:0,applied:index+1)}
#endif
// INPUT_PROBE_END
                                if let insertion=shortcutInsertion {lastDrop=insertion.index;model.insertShortcut(insertion.id,at:insertion.index)}
                                clearShortcutDrag()
                            },cancel:clearShortcutDrag)
                            .overlay(alignment:.top) {
                                if insertionBefore == item.id { insertionLine.offset(y:-6) }
                            }
                            .overlay(alignment:.bottom) {
                                if insertionAtEnd && model.saved.shortcuts.last?.id == item.id { insertionLine.offset(y:6) }
                            }
                            .overlay(alignment:.topLeading) {
                                if ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") {
                                    Text(VistaL10n.text("前落點")).font(.system(size:1)).frame(width:40,height:4).opacity(0.01)
                                        .accessibilityIdentifier("drop-before-\(item.name)")
                                }
                            }
                            .overlay(alignment:.bottomLeading) {
                                if ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") {
                                    Text(VistaL10n.text("落點")).font(.system(size:1)).frame(width:40,height:4).opacity(0.01)
                                        .accessibilityIdentifier("drop-after-\(item.name)").offset(y:8)
                                }
                            }
                            .background(GeometryReader {geometry in
                                Color.clear.preference(key:ShortcutFrameKey.self,value:[item.id:geometry.frame(in:.named("shortcutViewport"))])
                            })
                        } else {
                            Button {model.selectShortcut(item)} label:{
                                Label(item.name,systemImage:"folder").lineLimit(2)
                                    .frame(maxWidth:.infinity,alignment:.leading).padding(13)
                            }.buttonStyle(.plain)
                                .background(model.shortcutID==item.id ? BrowserBluePalette.selection.opacity(BrowserBluePalette.enabled ? 0.28:0.2):.clear,in:Capsule().inset(by:2)).buttonStyle(ColumnHeaderButtonStyle())
                                .accessibilityIdentifier("shortcut-\(item.name)")
                        }
                    }
                    }
                }.padding(.horizontal,18).padding(.top,12).padding(.bottom,18)
                    .onPreferenceChange(ShortcutFrameKey.self){shortcutFrames=$0;refreshShortcutInsertion()}
            }
            .coordinateSpace(name:"shortcutViewport")
            .scrollPosition($sidebarPosition)
            .onGeometryChange(for:CGSize.self){$0.size} action:{sidebarViewport=$0}
            .onScrollGeometryChange(for:CGSize.self){CGSize(width:$0.contentOffset.y,height:$0.contentSize.height)} action:{_,value in 
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.scroll(offset:value.width)
#endif
// INPUT_PROBE_END
sidebarGeometry=value}
            .accessibilityIdentifier("shortcutSidebarScroll")
            .overlay(alignment:.bottomLeading) {
                if ProcessInfo.processInfo.arguments.contains("--long-shortcuts") {
                    Text(VistaL10n.text("下緣")).font(.system(size:1)).frame(width:40,height:8).opacity(0.01).padding(.bottom,3).accessibilityIdentifier("shortcutBottomEdge")
                }
            }
            .overlay(alignment:.topLeading) {
                if ProcessInfo.processInfo.arguments.contains("--long-shortcuts") {
                    Text(VistaL10n.text("上緣")).font(.system(size:1)).frame(width:40,height:8).opacity(0.01).padding(.top,3).accessibilityIdentifier("shortcutTopEdge")
                }
            }
            .task(id:shortcutDrag?.id) {
                while !Task.isCancelled,let drag=shortcutDrag,model.editing {
                    let next=ShortcutAutoScroll.nextOffset(pointer:drag.point,viewport:sidebarViewport,offset:sidebarGeometry.width,contentHeight:sidebarGeometry.height,elapsed:0.05)
                    if abs(next-sidebarGeometry.width)>0.1 {autoTicks += 1;sidebarPosition.scrollTo(y:next)}
                    do {try await Task.sleep(for:.milliseconds(50))} catch {break}
                }
            }

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
            .onAppear {ShortcutInputMemoryProbe.shared.editing(model.editing)}
#endif
// INPUT_PROBE_END
            .onChange(of:model.editing){_,_ in
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.editing(model.editing)
#endif
// INPUT_PROBE_END
 clearShortcutDrag()}
            .onDisappear{
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.boundary(.browserDisappeared,active:shortcutDrag?.id);ShortcutInputMemoryProbe.shared.stop()
#endif
// INPUT_PROBE_END
clearShortcutDrag()}
            Spacer(minLength:0)
            if ProcessInfo.processInfo.arguments.contains("--long-shortcuts") {
                Text("ticks=\(autoTicks);drop=\(lastDrop);active=\(shortcutDrag != nil);order="+model.saved.shortcuts.map(\.name).joined(separator:","))
                    .font(.system(size:1)).frame(height:1).accessibilityIdentifier("shortcutDragTestState")
            }
            Button(VistaL10n.text("關於 Vista"),systemImage:"info.circle") {showingAbout=true}
                .buttonStyle(.plain).padding(.horizontal,30).padding(.top,10).padding(.bottom,24)
                .accessibilityIdentifier("vistaAbout")
        }.background(.black.opacity(0.08))
    }
    private func clearShortcutDrag() {
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.boundary(.cleared,active:shortcutDrag?.id)
#endif
// INPUT_PROBE_END
shortcutDrag=nil;shortcutInsertion=nil}
    private func refreshShortcutInsertion() {
        guard let drag=shortcutDrag,model.editing,drag.point.y>=0,drag.point.y<=sidebarViewport.height else {shortcutInsertion=nil;return}
        let slot=ShortcutInsertion.index(dragged:drag.id,ordered:model.saved.shortcuts.map(\.id),frames:shortcutFrames,point:drag.point)
        shortcutInsertion=slot.map{(drag.id,$0)}
    }
    private var insertionBefore:UUID? {
        guard let insertion=shortcutInsertion else{return nil}
        let remaining=model.saved.shortcuts.filter{$0.id != insertion.id}
        return insertion.index < remaining.count ? remaining[insertion.index].id:nil
    }
    private var insertionAtEnd:Bool {shortcutInsertion != nil && insertionBefore == nil}
    private var insertionLine:some View {
        Capsule().fill(BrowserBluePalette.emphasis).frame(height:3)
            .allowsHitTesting(false).accessibilityLabel(VistaL10n.text("捷徑插入位置"))
            .accessibilityIdentifier("shortcutInsertionIndicator")
    }
    private var parentListing:some View {
        LazyVStack(spacing:4) {
            ForEach(model.parentEntries) {entry in
                Button {model.openParent(entry)} label:{
                    Label(entry.name,systemImage:entry.kind == .directory ? "folder":"doc")
                        .lineLimit(2).frame(maxWidth:.infinity,alignment:.leading).padding(12)
                }.buttonStyle(.plain)
                    .background(entry.name==model.components.last ? BrowserBluePalette.selection.opacity(BrowserBluePalette.enabled ? 0.28:0.2):.clear,in:Capsule().inset(by:2)).buttonStyle(ColumnHeaderButtonStyle())
                    .accessibilityIdentifier("parent-\(entry.name)")
            }
            if model.parentLoading {ProgressView(VistaL10n.text("載入中…"))}
            if let error=model.parentError {Text(error);Button(VistaL10n.text("重試上層"),action:model.loadParent)}
            if model.parentOffset != nil && !model.parentLoading && model.parentError == nil {
                Button(VistaL10n.text("載入更多上層項目"),action:model.loadParent).onAppear{model.loadParent()}
            }
        }
    }
    private var listingMaxWidth:CGFloat {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") && ProcessInfo.processInfo.arguments.contains("--narrow-list") {return 440}
        #endif
        return .infinity
    }
    private var visibleColumns:[DirectorySort.Field] {
        [.name]+(model.showModified ? [.modified]:[])+(model.showCreated ? [.created]:[])+(model.showSize ? [.size]:[])+(model.tagsVisible ? [.tags]:[])
    }
    private func bounds(_ field:DirectorySort.Field) -> ClosedRange<CGFloat> {
        switch field {case .name:return 160...600;case .modified,.created:return 140...360;case .size:return 100...240;case .tags:return 100...260}
    }
    private let listingLeadingInset: CGFloat = 18
    private let listingTrailingInset: CGFloat = 10
    private var listingHorizontalAllowance: CGFloat { 20 + listingLeadingInset + listingTrailingInset }
    private let automaticNameMinimum:CGFloat=200
    /// Use identical width and leading alignment for header and file rows, including
    /// when fitting leaves surplus space or the fixed columns exceed the viewport.
    private func listingCanvasWidth(available:CGFloat)->CGFloat {
        let columns=visibleColumns
        let fixed=columns.reduce(CGFloat(0)) {$0+width($1,available:available)}
        return max(available,listingHorizontalAllowance+fixed+CGFloat(max(0,columns.count-1))*8)
    }
    private func width(_ field:DirectorySort.Field,available:CGFloat) -> CGFloat {
        if let custom=customWidths[field] {return custom}
        switch field {
        case .modified,.created:return dateColumnWidth
        case .size:return sizeColumnWidth
        case .tags:return 150
        case .name:
            let other=visibleColumns.filter{$0 != .name}.reduce(CGFloat(0)) {$0+width($1,available:available)+8}
            return max(automaticNameMinimum,available-listingHorizontalAllowance-other)
        }
    }
    private func resize(_ field:DirectorySort.Field,to value:CGFloat) {

        customWidths[field]=min(bounds(field).upperBound,max(bounds(field).lowerBound,value))
    }
    private func fit(_ field:DirectorySort.Field) {
        let font=UIFont.preferredFont(forTextStyle:.body)
        let texts=model.entries.map { entry -> String in
            switch field {
            case .tags:return entry.finderTags.label
            case .name:return entry.name
            case .modified:return BrowserDateText.string(entry.modifiedAt)
            case .created:return BrowserDateText.string(entry.createdAt)
            case .size:return entry.kind == .directory ? "—":BrowserSizeText.string(entry.byteSize)
            }
        }
        let measured=texts.reduce(CGFloat(0)) {max($0,($1 as NSString).size(withAttributes:[.font:font]).width)}
        let title:String
        switch field {case .name:title=VistaL10n.text("名稱");case .modified:title=VistaL10n.text("修改日期");case .created:title=VistaL10n.text("製作日期");case .size:title=VistaL10n.text("檔案大小");case .tags:title=VistaL10n.text("標籤")}
        let titleWidth=(title as NSString).size(withAttributes:[.font:UIFont.preferredFont(forTextStyle:.subheadline)]).width
        let headerChrome:CGFloat
        switch field {
        case .name: headerChrome=BrowserColumnMetrics.resizeTargetSide+64 // label inset, sort arrow and breathing room
        case .size: headerChrome=37
        case .tags: headerChrome=93
        default: headerChrome=85
        }
        let bodyChrome = field == .name
            ? BrowserColumnMetrics.nameIconWidth + BrowserColumnMetrics.nameIconSpacing + BrowserColumnMetrics.nameDividerReserve
            : 12
        let natural=max(ceil(measured)+bodyChrome,ceil(titleWidth+headerChrome))
        resize(field,to:field == .name ? max(natural,automaticNameMinimum):natural)
    }
    private func columnHeader(_ title:String,_ field:DirectorySort.Field,available:CGFloat) -> some View {
        let currentWidth=width(field,available:available)
        return HStack(spacing:0) {
            Button {model.sortBy(field)} label:{
                HStack(spacing:5) {
                    Text(title).lineLimit(1).accessibilityIdentifier("column-title-"+field.rawValue)
                    if model.visibleSort.field == field {Image(systemName:model.visibleSort.ascending ? "arrow.up":"arrow.down").accessibilityIdentifier("column-arrow-"+field.rawValue)}
                }.accessibilityElement(children:.contain).accessibilityIdentifier("column-heading-"+field.rawValue).font(.subheadline.bold()).padding(.leading,field == .name ? 40:0).frame(maxWidth:.infinity,alignment:field == .name ? .leading:.center).frame(height:60).contentShape(.interaction,Capsule()).contentShape(.hoverEffect,Capsule())
            }.buttonStyle(ColumnHeaderButtonStyle()).padding(.leading,field == .name ? -10:0).accessibilityIdentifier("sort-"+field.rawValue)
                .accessibilityValue(model.visibleSort.field == field ? (model.visibleSort.ascending ? VistaL10n.text("升冪"):VistaL10n.text("降冪")):VistaL10n.text("未排序"))
            if field != .size {
                ColumnResizeHandle(title:title,width:currentWidth,onResize:{resize(field,to:$0)},onFit:{fit(field)})
                    .accessibilityIdentifier("resize-"+field.rawValue)
            }
        }.frame(width:currentWidth)
        .overlay(alignment:.trailing) {
            if field == .size {
                ColumnResizeHandle(title:title,width:currentWidth,onResize:{resize(field,to:$0)},onFit:{fit(field)})
                    .frame(width:60,height:60).offset(x:30)
                    .accessibilityIdentifier("resize-"+field.rawValue)
            }
        }
    }
    #if DEBUG
    private func testWindowWidth(_ value:CGFloat,height:CGFloat=720) {
        guard let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first else{return}
        scene.requestGeometryUpdate(.Vision(size:CGSize(width:value,height:height)))
    }
    #endif
    private var directory:some View {
        VStack(alignment:.leading,spacing:0) {
            if let source=model.source {
                HStack(spacing:14) {
                    Button(action:model.back){Image(systemName:"chevron.left")}.disabled(!model.canGoBack)
                        .accessibilityLabel(VistaL10n.text("回上層")).accessibilityIdentifier("folderBack")
                    VStack(alignment:.leading,spacing:4) {
                        Text(model.currentTitle).font(.title2.bold()).lineLimit(1).accessibilityIdentifier("folderTitle")
                        Text(source.isDemo ? VistaL10n.text("%@ · 示範來源" , String(describing: source.name)) : source.name.trimmingCharacters(in:.whitespacesAndNewlines).nonempty ?? source.server)
                            .font(.body).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("browserSourceName")
                    }
                    Spacer()
                    #if DEBUG
                    if model.deleteFixtureEnabled {
                        Text(model.entries.contains(where: {$0.name == "測試 101.mp4"}) ? "101 ready" : "101 pending")
                            .accessibilityIdentifier("deleteFixturePageBoundary")
                    }
                    if ProcessInfo.processInfo.arguments.contains("--window-resize-test") && ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") {
                        Button(VistaL10n.text("窄窗")){testWindowWidth(880)}.accessibilityIdentifier("testNarrowWindow")
                        Button(VistaL10n.text("寬窗")){testWindowWidth(1400)}.accessibilityIdentifier("testWideWindow")
                        if ProcessInfo.processInfo.arguments.contains("--sidebar-inset-test") {
                            Button(VistaL10n.text("低窗")){testWindowWidth(1100,height:620)}.accessibilityIdentifier("testShortWindow")
                            Button(VistaL10n.text("高窗")){testWindowWidth(1100,height:900)}.accessibilityIdentifier("testTallWindow")
                        }
                    }
                    #endif
                    if !model.editing {
                        Menu {
                            Toggle(VistaL10n.text("修改日期"),isOn:$model.showModified).menuActionDismissBehavior(.enabled).accessibilityIdentifier("toggleModified")
                            Toggle(VistaL10n.text("製作日期"),isOn:$model.showCreated).menuActionDismissBehavior(.enabled).accessibilityIdentifier("toggleCreated")
                            Toggle(VistaL10n.text("檔案大小"),isOn:$model.showSize).menuActionDismissBehavior(.enabled).accessibilityIdentifier("toggleSize")
                            if model.tagsAvailable {Toggle(VistaL10n.text("標籤"),isOn:$model.showTags).menuActionDismissBehavior(.enabled).accessibilityIdentifier("toggleTags")}
                            Button(VistaL10n.text("重新整理資料夾"),action:model.refreshDirectory).accessibilityIdentifier("refreshDirectory")
                            Divider()
                            Button(VistaL10n.text("符合內容")){for field in visibleColumns {fit(field)}}.accessibilityIdentifier("fitColumns")
                                .help(VistaL10n.text("依目前已載入的項目調整欄寬"))
                            Button(VistaL10n.text("重設欄寬")){customWidths=[:]}.accessibilityIdentifier("resetColumns")
                        } label:{Image(systemName:"line.3.horizontal.decrease")}
                        .accessibilityLabel(VistaL10n.text("顯示欄位")).accessibilityIdentifier("columnOptions")
                        .onChange(of:model.showModified) {if !model.showModified && model.sort.field == .modified {model.sortBy(.name)}}
                        .onChange(of:model.showTags) {model.tagsVisibilityChanged()}
                        .onChange(of:model.editing) {model.tagsVisibilityChanged()}
                        .onChange(of:model.showCreated) {if !model.showCreated && model.sort.field == .created {model.sortBy(.name)}}
                        .onChange(of:model.showSize) {if !model.showSize && model.sort.field == .size {model.sortBy(.name)}}
                    }
                    if model.editing && !model.isHostRoot {
                        Button(model.alreadySaved ? VistaL10n.text("已加入"):VistaL10n.text("加入捷徑"),systemImage:model.alreadySaved ? "checkmark":"plus") {model.addShortcut()}
                            .disabled(model.alreadySaved || model.loading || model.error != nil).accessibilityIdentifier("addShortcut")
                    }
                }.padding(24)
                HStack(alignment:.bottom,spacing:16) {
                    Text("/"+model.components.joined(separator:"/")).font(.body).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityIdentifier("prototypePath").accessibilityValue(model.tagTestValue)
                if model.tagReportVisible {
                    HStack(alignment:.bottom,spacing:8) {
                        if model.tagsLoading {ProgressView().controlSize(.small)}
                        Text(model.tagSortMessage ?? VistaL10n.text("準備讀取當層標籤")).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("tagSortStatus")
                        if model.tagsLoading {Text("\(model.tagProgress) / \(model.entries.count)").font(.caption).accessibilityIdentifier("tagSortProgress")}
                        if model.fullTagSortRunning {Button(VistaL10n.text("取消"),action:model.cancelTagSort).accessibilityIdentifier("cancelTagSort")}
                        else if model.tagsPaused {Button(VistaL10n.text("繼續讀取"),action:model.resumeTags).accessibilityIdentifier("resumeTags")}
                        else if model.tagUnresolved>0 {
                            Button(VistaL10n.text("重試未完成"),action:model.retryTags).accessibilityIdentifier("retryTagSort")
                            if model.sort.field == .tags {Button(VistaL10n.text("只排序已取得項目"),action:model.sortAvailableTags).accessibilityIdentifier("partialTagSort")}
                        }
                    }.frame(maxWidth:480,alignment:.trailing)
                }
                }.padding(.horizontal,24).padding(.bottom,14)
                if model.isHostRoot {
                    HStack {
                        TextField(VistaL10n.text("手動指定分享"),text:$model.manualShare).textFieldStyle(.roundedBorder).accessibilityIdentifier("manualShare")
                        Button(VistaL10n.text("開啟"),action:model.openManualShare).accessibilityIdentifier("openManualShare")
                    }.padding(.horizontal,24).padding(.bottom,14)
                }
                Divider()
                GeometryReader { geometry in
                VStack(spacing:0) {
                        if !model.editing {
                            HStack(spacing:8) {
                                columnHeader(VistaL10n.text("名稱"),.name,available:geometry.size.width-16)
                                if model.showModified {columnHeader(VistaL10n.text("修改日期"),.modified,available:geometry.size.width-16)}
                                if model.showCreated {columnHeader(VistaL10n.text("製作日期"),.created,available:geometry.size.width-16)}
                                if model.showSize {columnHeader(VistaL10n.text("檔案大小"),.size,available:geometry.size.width-16)}
                                if model.tagsVisible {columnHeader(VistaL10n.text("標籤"),.tags,available:geometry.size.width-16)}
                                Color.clear.frame(width:12,height:1)
                            }.padding(.leading,listingLeadingInset).padding(.trailing,listingTrailingInset).padding(.vertical,8)
                            .frame(width:listingCanvasWidth(available:geometry.size.width-16),alignment:.leading)
                            .frame(width:max(0,geometry.size.width-16),alignment:.leading).padding(.horizontal,8).clipped()
                        }

                List {
                        ForEach(model.entries) {entry in
                            directoryRow(entry,available:geometry.size.width-16)
                        }
                        if model.loading {ProgressView(VistaL10n.text("載入中…")).padding()}
                        if let error=model.error {
                            VStack(spacing:12) {
                                Text(error).multilineTextAlignment(.center).accessibilityIdentifier("listingError")
                                HStack {
                                    Button(VistaL10n.text("重試"),action:model.loadMore)
                                    if !source.isDemo {Button(VistaL10n.text("重新登入")){model.beginConnection(source,reauthenticate:true)}.accessibilityIdentifier("reconnectSMB")}
                                }
                            }.padding(24)
                        } else if !model.loading && model.nextOffset == nil && (model.isHostRoot ? model.entries.isEmpty : !model.entries.contains(where: { $0.kind == .video })) {
                            VStack(spacing:12) {
                                Image(systemName:"folder").font(.largeTitle).foregroundStyle(.secondary)
                                Text(model.isHostRoot ? VistaL10n.text("沒有可列出的分享"):VistaL10n.text("沒有可瀏覽的影片")).font(.headline).accessibilityIdentifier("emptyDirectoryLabel")
                            }.frame(maxWidth:.infinity,alignment:.top).padding(.top,24)
                        }
                        if model.nextOffset != nil && !model.loading && model.error == nil {
                            Button(VistaL10n.text("載入更多"),action:model.loadMore).padding().onAppear{model.loadMore()}
                        }
                }.listStyle(.plain).clipped().id(model.listingRevision).accessibilityIdentifier("directoryScroll")

                }
                }.frame(maxWidth:listingMaxWidth,alignment:.topLeading)
            } else {
                Spacer()
                VStack(spacing:16) {
                    Image(systemName:model.editing ? "folder.badge.plus":"star.square.on.square").font(.system(size:42)).foregroundStyle(.secondary)
                    Text(model.editing ? VistaL10n.text("選擇要加入的資料夾"):VistaL10n.text("把常用資料夾放在這裡")).font(.title2.bold())
                    Text(model.editing ? VistaL10n.text("從左側來源開始瀏覽。"):VistaL10n.text("建立捷徑，下次直接開啟。")).foregroundStyle(.secondary)
                    if !model.editing {Button(VistaL10n.text("編輯捷徑")){model.toggleEditing()}.buttonStyle(.borderedProminent).accessibilityIdentifier("emptyEdit")}
                }.frame(maxWidth:.infinity)
                Spacer()
            }
            if let notice=model.notice {Text(notice).font(.callout).foregroundStyle(.secondary).padding(20).accessibilityIdentifier("prototypeNotice")}
        }
    }
    @ViewBuilder private func directoryRow(_ entry:FileEntry,available:CGFloat)->some View {
        let tagColumnVisible = !model.editing && model.tagsVisible
        let directory = entry.kind == .directory
        let tagWidth = tagColumnVisible ? width(.tags,available:available) : 0
        let tagLeading = tagColumnVisible ? visibleColumns.prefix(while:{$0 != .tags}).reduce(listingLeadingInset) {
            $0+width($1,available:available)+8
        } : 0
        let tagControls = tagColumnVisible ? tagSettings(for:entry) : nil
        let tagHasAction = tagControls?.canAdd == true || (tagColumnVisible && !entry.finderTags.displayTags.isEmpty)
        let deletion=model.fileDeletionCandidate(entry)
        let swipeKey=deletion.map {SwipeRowKey(source:$0.sourceID,path:$0.path,entry:entry.id)}
        let tagPaused=swipeKey != nil && revealedDeleteRow == swipeKey
        let fileArea = BrowserFileHitShape(excluding:tagHasAction ? tagLeading..<(tagLeading+tagWidth) : nil)
        let openButton = Button {model.open(entry)} label:{
            HStack(spacing:8) {
                HStack(spacing:BrowserColumnMetrics.nameIconSpacing) {
                    Image(systemName:entry.browserSymbolName)
                        .foregroundStyle(directory ? BrowserBluePalette.folder:Color.secondary).font(.body)
                        .frame(width:BrowserColumnMetrics.nameIconWidth)
                    Text(entry.name).font(.body).lineLimit(2).truncationMode(.middle)
                        .frame(maxWidth:.infinity,alignment:.leading).accessibilityIdentifier("entry-name-"+entry.name)
                }
                .padding(.trailing,model.editing ? 0:BrowserColumnMetrics.nameDividerReserve)
                .frame(width:model.editing ? nil:width(.name,available:available),alignment:.leading)
                if !model.editing && model.showModified {
                    Text(BrowserDateText.string(entry.modifiedAt)).font(.body).lineLimit(1).foregroundStyle(.secondary)
                        .frame(width:width(.modified,available:available),alignment:.leading).accessibilityIdentifier("modified-"+entry.name)
                }
                if !model.editing && model.showCreated {
                    Text(BrowserDateText.string(entry.createdAt)).font(.body).lineLimit(1).foregroundStyle(.secondary)
                        .frame(width:width(.created,available:available),alignment:.leading)
                }
                if !model.editing && model.showSize {
                    Text(directory ? "—":BrowserSizeText.string(entry.byteSize)).font(.body).lineLimit(1)
                        .foregroundStyle(.secondary).padding(.trailing,12).frame(width:width(.size,available:available),alignment:.trailing)
                        .accessibilityIdentifier("size-"+entry.name)
                }
                if tagColumnVisible {Color.clear.frame(width:tagWidth,height:1).accessibilityHidden(true)}
                directoryChevron(directory)
            }
            .padding(.leading,listingLeadingInset)
            .padding(.trailing,listingTrailingInset)
            .padding(.vertical,12)
            .frame(width:model.editing ? nil:listingCanvasWidth(available:available),alignment:.leading)
            // The inner canvas can be wider than the List row. Prevent List from
            // centering its overflow; keep the left edge fixed like the header.
            .frame(width:model.editing ? nil:max(0,available),alignment:.leading)
            .frame(maxWidth:.infinity,minHeight:52,alignment:.leading)
            .contentShape(.interaction,fileArea)
        }.accessibilityValue(model.selection==entry.id ? VistaL10n.text("已選取"):"")
            .accessibilityIdentifier("entry-"+entry.name)
        let row = Group {
            if directory {openButton.buttonStyle(.plain).hoverEffectDisabled()}
            else {openButton.buttonStyle(BrowserFileButtonStyle(hitShape:fileArea))}
        }
        .overlay(alignment:.leading) {
            if let tagControls {
                FinderTagInitials(state:entry.finderTags,availableWidth:max(0,tagWidth-8),
                                  settings:tagControls,accessibilityID:"tags-"+entry.id,interactionSuppressed:tagPaused)
                    .frame(width:tagWidth,alignment:.leading)
                    .padding(.leading,tagLeading)
            }
        }
        .background(!directory && model.selection==entry.id ? BrowserBluePalette.selection.opacity(BrowserBluePalette.enabled ? 0.24:0.15):.clear,in:Capsule().inset(by:2))
        .listRowInsets(EdgeInsets(top:2,leading:0,bottom:2,trailing:0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        // Disable the List host highlight; the file Button supplies an exclusive full-width one.
        .listRowHoverEffectDisabled()
        if let deletion,let swipeKey {
            if #available(visionOS 27.0,*) {
                row.swipeActions(edge:.trailing,allowsFullSwipe:false) {
                    revealDeleteButton(for:deletion)
                } onPresentationChanged: { presented in
                    if presented {revealedDeleteRow=swipeKey}
                    else if revealedDeleteRow==swipeKey {revealedDeleteRow=nil}
                }
                .onDisappear {if revealedDeleteRow==swipeKey {revealedDeleteRow=nil}}
            } else {
                row.swipeActions(edge:.trailing,allowsFullSwipe:false) {revealDeleteButton(for:deletion)}
            }
        } else {row}
    }

    private func revealDeleteButton(for target:ShortcutBrowserModel.FileDeletion)->some View {
        Button(VistaL10n.text("刪除"),systemImage:"trash",role:.destructive) {
            pendingFileDeletion=target
        }.accessibilityIdentifier("deleteSMBFile")
    }

    private func directoryChevron(_ visible:Bool)->some View {
        Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary)
            .opacity(visible ? 1:0).frame(width:12).accessibilityHidden(true)
    }

    private func tagSettings(for entry:FileEntry) -> FinderTagInitials.Settings {
        let target=model.finderTagTarget(entry)
        return .init(canAdd:target != nil,suggestions:{applied in model.suggestedFinderTags(excluding:applied)},forget:{tag in
            guard let target else {return VistaL10n.text("檔案列表已變更，請重新長按標籤欄。")}
            return model.forgetSuggestedFinderTag(tag,on:target)
        },write:{edit,manuallyEntered in
            guard let target else {return VistaL10n.text("此檔案暫時無法修改標籤。")}
            return await model.editFinderTag(edit,on:target,manuallyEntered:manuallyEntered)
        })
    }
    private var formWidth:CGFloat {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--narrow-form") {return 360}
        #endif
        return 600
    }
    private var connectionForm:some View {
        ScrollView {
        VStack(alignment:.leading,spacing:18) {
            HStack {Text(model.connectionSourceID == nil ? VistaL10n.text("登入 SMB 主機"):VistaL10n.text("主機設定")).font(.title2.bold());Spacer();Button(VistaL10n.text("取消"),action:model.cancelConnection)}
            HStack {
            TextField(VistaL10n.text("伺服器，例如 nas.example.test"),text:$model.server).keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(model.connectionSourceID != nil).accessibilityIdentifier("prototypeServer")
            if model.connectionSourceID == nil {
                Button(VistaL10n.text("瀏覽網路"),systemImage:"network") {browsingNetwork.toggle();if browsingNetwork {discovery.start()}else{discovery.stop()}}
                    .labelStyle(.iconOnly).accessibilityIdentifier("browseNetwork")
            }
            }
            if browsingNetwork {
                if discovery.devices.isEmpty && (discovery.running || discovery.resolving) {
                    Text(VistaL10n.text("正在尋找 SMB 主機…")).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("discoveryStatus")
                }
                if discovery.hasStaleResults {Text(VistaL10n.text("上次結果尚未確認。")).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("staleDiscovery")}
                BubbleLayout {
                    ForEach(discovery.devices) {device in
                        Button(device.name){discovery.select(device)}.buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .disabled(discovery.resolving || !discovery.isCurrent(device)).accessibilityIdentifier("discovered-\(device.name)")
                    }
                }
                if let message=discovery.message {Text(message).font(.caption).foregroundStyle(.secondary)}
            }
            TextField(VistaL10n.text("顯示名稱（選填）"),text:$model.connectionName).keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("connectionName")
            TextField(VistaL10n.text("使用者名稱"),text:$model.username).keyboardType(.asciiCapable).focused($connectionFocus,equals:.username).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("prototypeUsername")
            SecureField(VistaL10n.text("密碼"),text:$model.password).keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.password).accessibilityIdentifier("prototypePassword")
            if !model.reauthenticating {
                VStack(alignment:.leading,spacing:5) {
                    Toggle(isOn:$model.draftShowsSMBDeleteOption) {
                        Text(VistaL10n.text("顯示刪除選項"))
                    }.toggleStyle(.switch).accessibilityIdentifier("showSMBDeleteOption")
                    Text(VistaL10n.text("開啟後，可在此來源的檔案列左滑顯示「刪除」。此設定不會變更 SMB 權限；能否刪除由伺服器依登入帳號判定。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("showSMBDeleteOptionExplanation")
                }
            }
            if model.fallbackAuthentication {
                TextField(VistaL10n.text("已知分享（用來驗證登入）"),text:$model.manualShare).keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("fallbackShare")
            }
            if model.offerFallbackAuthentication && !model.fallbackAuthentication {
                Button(VistaL10n.text("改用已知分享驗證")){model.fallbackAuthentication=true}.accessibilityIdentifier("fallbackAuthentication")
            }
            Text(model.reauthenticating ? VistaL10n.text("重新輸入帳密，或使用系統提供的密碼自動填入。"):VistaL10n.text("連線設定會保存，密碼存於 Vista 的 Keychain。"))
                .font(.caption).foregroundStyle(.secondary)
            if model.connectionSourceID != nil && !model.reauthenticating {
                Text(VistaL10n.text("只改顯示名稱或刪除選項不需輸入密碼；更換帳號需重新驗證。")).font(.caption).foregroundStyle(.secondary)
            }
            if let error=model.error {Text(error).foregroundStyle(.orange).accessibilityIdentifier("connectionError")}
            if model.connecting {ProgressView(VistaL10n.text("正在連線…"))}
            HStack(spacing:16) {
            Button(model.connectionSourceID == nil ? VistaL10n.text("連線並保存"):VistaL10n.text("儲存變更"),action:model.connect).buttonStyle(.borderedProminent).disabled(model.connecting).accessibilityIdentifier("prototypeConnect")
                if let source=model.saved.sources.first(where:{$0.id==model.connectionSourceID}) {
                    Button(VistaL10n.text("移除主機"),role:.destructive){removingSource=source}
                        .buttonStyle(.bordered).disabled(model.connecting).accessibilityIdentifier("sourceRemove-\(source.name)")
                }
            }
            Spacer()
        }.textFieldStyle(.roundedBorder).padding(32).frame(maxWidth:formWidth).frame(maxWidth:.infinity,alignment:.center)
        }
    }
}
private struct InlineSavedNameField:View {
    let name:String,title:String,identifier:String,cancelIdentifier:String
    var rename:(String)->Void
    @State private var draft=""
    @State private var original=""
    @State private var editing=false
    @FocusState private var focused:Bool
    var body:some View {
        HStack(spacing:8) {
            if editing {
            TextField(title,text:$draft).textFieldStyle(.plain)
                .padding(10)
                .background(.white.opacity(0.025),in:Capsule())
                .clipShape(Capsule())
                .contentShape(.interaction,Capsule()).contentShape(.hoverEffect,Capsule())
                .focused($focused).accessibilityIdentifier(identifier)
                .onChange(of:draft){_,value in
                    if focused,SavedLocations.validName(value.trimmingCharacters(in:.whitespacesAndNewlines)) {rename(value)}
                }
                .onSubmit{focused=false}
                .onAppear{focused=true}
            } else {
                Button {original=name;draft=name;editing=true} label:{
                    Text(name).frame(maxWidth:.infinity,alignment:.leading).padding(10)
                        .background(.white.opacity(0.025),in:Capsule()).padding(2)
                }.buttonStyle(ColumnHeaderButtonStyle())
                    .accessibilityLabel(title).accessibilityValue(name).accessibilityIdentifier(identifier)
            }
            if focused {
                Button {let restore=original;focused=false;draft=restore;rename(restore)} label:{Image(systemName:"xmark").font(.system(size:14,weight:.regular)).frame(width:18,height:18).padding(8).contentShape(Rectangle())}
                    .buttonStyle(.plain).accessibilityLabel(VistaL10n.text("取消改名")).accessibilityIdentifier(cancelIdentifier)
            }
        }
        .onAppear{draft=name;original=name}
        .onChange(of:focused){_,value in
            if value {original=name} else {draft=name;editing=false}
        }
        .onChange(of:name){_,value in if !focused {draft=value}}
    }
}

private struct LocalSourceNameRow:View {
    let source:SavedSource
    let selected:Bool
    var browse:()->Void
    var rename:(String)->Void
    var body:some View {
        HStack(spacing:8) {
            Button(action:browse){Image(systemName:"internaldrive").padding(10)}
                .buttonStyle(ColumnHeaderButtonStyle()).accessibilityLabel(VistaL10n.text("瀏覽 %@" , String(describing: source.name))).accessibilityIdentifier("savedLocalSource")
            InlineSavedNameField(name:source.name,title:VistaL10n.text("來源名稱"),identifier:"localSourceName",cancelIdentifier:"cancelLocalSourceName",rename:rename)
        }.background(selected ? BrowserBluePalette.selection.opacity(BrowserBluePalette.enabled ? 0.28:0.16):.clear,in:Capsule()).padding(2)
    }
}

private struct ShortcutEditRow:View {
    let item:FolderShortcut
    var rename:(String)->Void
    var remove:()->Void
    var preview:(CGPoint)->Void
    var move:(CGPoint)->Void
    var cancel:()->Void
    @GestureState private var dragging=false
    @State private var receivedPress=false
    var body:some View {
        HStack(spacing:8) {
            Image(systemName:"line.3.horizontal")
                .frame(width:44,height:44)
                .contentShape(.interaction,Capsule().inset(by:4))
                .contentShape(.hoverEffect,Capsule().inset(by:4))
                .hoverEffect(.highlight)
                .foregroundStyle(dragging ? BrowserBluePalette.emphasis:Color.secondary)
                .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("shortcutViewport"))
                    .updating($dragging){_,state,_ in state=true}
                    .onChanged{receivedPress=true;preview($0.location)}
                    .onEnded{move($0.location)})
                .accessibilityLabel(VistaL10n.text("拖拉排序 %@" , String(describing: item.name))).accessibilityIdentifier("drag-\(item.name)")
                .accessibilityValue((dragging ? VistaL10n.text("已按住"):VistaL10n.text("未按住")) + (ProcessInfo.processInfo.arguments.contains("--shortcut-ui-tests") && receivedPress ? VistaL10n.text("；已收到按住"):""))
            InlineSavedNameField(name:item.name,title:VistaL10n.text("捷徑名稱"),identifier:"rename-\(item.name)",cancelIdentifier:"cancelShortcutName",rename:rename)
            Button(action:remove){Image(systemName:"minus.circle").foregroundStyle(.secondary).frame(width:18,height:18).padding(8).contentShape(Rectangle())}
                .buttonStyle(.plain).accessibilityLabel(VistaL10n.text("移除 %@" , String(describing: item.name)))
                .accessibilityIdentifier("remove-\(item.name)")
        }.padding(.vertical,5)
            .onChange(of:dragging){_,active in
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.highlight(active,id:item.id)
#endif
// INPUT_PROBE_END
 if !active {cancel()}}
            .onDisappear{
// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
ShortcutInputMemoryProbe.shared.lifecycle(.rowDisappeared,id:item.id)
#endif
// INPUT_PROBE_END
cancel()}
    }
}
private struct ShortcutFrameKey:PreferenceKey {
    static let defaultValue:[UUID:CGRect]=[:]
    static func reduce(value:inout [UUID:CGRect],nextValue:()->[UUID:CGRect]) {value.merge(nextValue()){_,new in new}}
}

private struct BubbleLayout:Layout {
    var spacing:CGFloat=8
    private func measured(_ subviews:Subviews,width:CGFloat)->[CGSize] {
        subviews.map{$0.sizeThatFits(ProposedViewSize(width:width,height:nil))}
    }
    func sizeThatFits(proposal:ProposedViewSize,subviews:Subviews,cache:inout ())->CGSize {
        let width=proposal.width ?? 400
        let flow=BubbleFlow.positions(sizes:measured(subviews,width:width),width:width,spacing:spacing)
        return CGSize(width:width,height:flow.height)
    }
    func placeSubviews(in bounds:CGRect,proposal:ProposedViewSize,subviews:Subviews,cache:inout ()) {
        let sizes=measured(subviews,width:bounds.width)
        let flow=BubbleFlow.positions(sizes:sizes,width:bounds.width,spacing:spacing)
        for (index,view) in subviews.enumerated() {
            view.place(at:CGPoint(x:bounds.minX+flow.points[index].x,y:bounds.minY+flow.points[index].y),anchor:.topLeading,proposal:ProposedViewSize(width:min(bounds.width,sizes[index].width),height:sizes[index].height))
        }
    }
}

private enum BrowserColumnMetrics {
    static let resizeTargetSide:CGFloat=60
    static let dividerLineWidth:CGFloat=2
    static let nameIconWidth:CGFloat=22
    static let nameIconSpacing:CGFloat=8
    // The visible stroke is centered in the trailing resize target, not at the cell edge.
    static let nameDividerReserve=resizeTargetSide/2+dividerLineWidth/2+8
    // In the tags header the resize target sits inside the trailing edge.
    // ResizeGripView draws the visible divider through the center of that target.
    static let tagDividerInset=resizeTargetSide/2
    static let tagHoverDividerClearance:CGFloat=10
}

private struct ColumnResizeHandle:UIViewRepresentable {
    let title:String
    let width:CGFloat
    var onResize:(CGFloat)->Void
    var onFit:()->Void
    func makeUIView(context:Context) -> ResizeGripView {ResizeGripView()}
    func updateUIView(_ view:ResizeGripView,context:Context) {
        view.currentWidth=width;view.onResize=onResize;view.onFit=onFit
        view.accessibilityLabel=VistaL10n.text("調整%@欄寬" , String(describing: title));view.accessibilityValue="\(Int(width))"
    }
    func sizeThatFits(_ proposal:ProposedViewSize,uiView:ResizeGripView,context:Context) -> CGSize? {
        CGSize(width:BrowserColumnMetrics.resizeTargetSide,height:BrowserColumnMetrics.resizeTargetSide)
    }
}
private final class ResizeGripView:UIView,UIGestureRecognizerDelegate {
    var currentWidth:CGFloat=200
    var onResize:((CGFloat)->Void)?
    var onFit:(()->Void)?
    private var initialWidth:CGFloat=200
    private let line=UIView()
    override init(frame:CGRect) {
        super.init(frame:frame)
        isAccessibilityElement=true;accessibilityTraits = .adjustable
        line.backgroundColor=UIColor.secondaryLabel.withAlphaComponent(0.35);line.layer.cornerRadius=1
        addSubview(line)
        let pan=UIPanGestureRecognizer(target:self,action:#selector(drag(_:)))
        pan.delegate=self;addGestureRecognizer(pan)
        let doubleTap=UITapGestureRecognizer(target:self,action:#selector(fitContent))
        doubleTap.numberOfTapsRequired=2;addGestureRecognizer(doubleTap)
        accessibilityCustomActions=[UIAccessibilityCustomAction(name:VistaL10n.text("符合內容"),target:self,selector:#selector(accessibleFit))]
        // Keep the 60×60 gesture target; only the visible hover outline is a slim vertical capsule.
        hoverStyle=UIHoverStyle(effect:UIHoverHighlightEffect(),
            shape:.capsule.inset(by:UIEdgeInsets(top:6,left:16,bottom:6,right:16)))
    }
    required init?(coder:NSCoder) {fatalError("init(coder:) has not been implemented")}
    override func layoutSubviews() {super.layoutSubviews();line.frame=CGRect(x:bounds.midX-BrowserColumnMetrics.dividerLineWidth/2,y:bounds.midY-14,width:BrowserColumnMetrics.dividerLineWidth,height:28)}
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldBeRequiredToFailBy otherGestureRecognizer:UIGestureRecognizer)->Bool {
        gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer.view is UIScrollView
    }
    @objc private func drag(_ gesture:UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:initialWidth=currentWidth
        case .changed,.ended:onResize?(initialWidth+gesture.translation(in:superview).x)
        default:break
        }
    }
    @objc private func fitContent() {onFit?()}
    @objc private func accessibleFit()->Bool {onFit?();return true}
    override func accessibilityIncrement() {onResize?(currentWidth+20)}
    override func accessibilityDecrement() {onResize?(currentWidth-20)}
}

private struct FinderTagInitials:View {
    struct Settings {
        var canAdd: Bool
        var suggestions: ([FinderTag]) -> [FinderTag]
        var forget: (FinderTag) -> String?
        var write: (FinderTagParser.Edit,Bool) async -> String?
    }
    let state:FinderTagState
    let availableWidth:CGFloat
    let settings:Settings
    let accessibilityID:String
    let interactionSuppressed:Bool
    @State private var showingNames=false
    @State private var showingAddition=false
    @State private var requestedTag=""
    @State private var writing=false
    @State private var capturedForget: ((FinderTag) -> String?)?
    @State private var capturedWrite: ((FinderTagParser.Edit,Bool) async -> String?)?
    @State private var writeError:String?
    private var capacity:Int {max(1,Int((availableWidth+4)/32))}
    private var overflow:Bool {state.displayTags.count>capacity}
    private var shown:[FinderTag] {Array(state.displayTags.prefix(overflow ? max(0,capacity-1):capacity))}
    private var canShow:Bool {!interactionSuppressed && (!state.displayTags.isEmpty || settings.canAdd)}
    private var choices:[FinderTag] {
        settings.suggestions(state.displayTags)
    }
    private func showNames() {
        guard canShow else {return}
        showingAddition=false;requestedTag="";writeError=nil
        capturedWrite=settings.canAdd ? settings.write:nil
        capturedForget=settings.canAdd ? settings.forget:nil
        showingNames=true
    }
    private func edit(_ change:FinderTagParser.Edit,manuallyEntered:Bool=false) {
        guard !writing,let write=capturedWrite ?? (settings.canAdd ? settings.write:nil) else {return}
        writing=true;writeError=nil
        Task { @MainActor in
            let failure=await write(change,manuallyEntered)
            writing=false;writeError=failure
            if failure == nil {
                showingAddition=false;requestedTag=""
                if settings.canAdd {capturedWrite=settings.write}
            }
        }
    }
    @ViewBuilder private var candidateSection:some View {
        let available=choices
        if !available.isEmpty {
            Text(VistaL10n.text("可加入（%@）",String(available.count)))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("existingFinderTagCount")
            BubbleLayout(spacing:10) {
                ForEach(available,id:\.self) {tag in candidateChip(tag)}
            }
        }
    }
    private func candidateChip(_ tag:FinderTag)->some View {
        HStack(spacing:0) {
            Button {edit(.add(tag))} label: {
                Text(tag.name).multilineTextAlignment(.leading)
                    .padding(.leading,10).padding(.vertical,5)
                    .frame(minHeight:44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityIdentifier("applyFinderTag-"+tag.name)
                .disabled(writing || state == .failed)
            removeChipButton(label:VistaL10n.text("從候選移除標籤：%@",tag.name),
                             id:"forgetFinderTag-"+tag.name) {
                writeError=(capturedForget ?? settings.forget)(tag)
            }.disabled(writing)
        }
        .overlay {Capsule().strokeBorder(Color.secondary.opacity(0.65),lineWidth:1).allowsHitTesting(false)}
    }
    private func removeChipButton(label:String,id:String,action:@escaping ()->Void)->some View {
        Button(action:action) {
            Image(systemName:"xmark").font(.callout).scaleEffect(0.5).foregroundStyle(.secondary)
                .frame(width:44,height:44)
                .contentShape(.interaction,Rectangle())
                .contentShape(.hoverEffect,Circle().inset(by:11))
                .hoverEffect(.highlight)
        }.buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
    }
    var body:some View {
        let cell = Group {
            if !state.displayTags.isEmpty {
                HStack(spacing:4) {
                    ForEach(Array(shown.enumerated()),id:\.offset) {_,tag in
                        Text(tag.initial).font(.body).lineLimit(1).minimumScaleFactor(0.65)
                            .frame(width:28,height:28)
                            .overlay(Circle().stroke(Color.secondary,lineWidth:1))
                    }
                    if overflow {Text("…").frame(width:28,height:28)}
                }.foregroundStyle(.secondary)
            } else if case .loading=state {ProgressView().controlSize(.small)}
            else if state.isVisuallyEmpty {Color.clear.frame(height:28)}
            else {Text(state.label).font(.body).foregroundStyle(.secondary).lineLimit(1)}
        }.padding(.leading,8).frame(maxWidth:.infinity,minHeight:52,alignment:.leading)
            .contentShape(Rectangle())
            .accessibilityElement(children:.ignore).accessibilityLabel(state.label)
            .accessibilityIdentifier(accessibilityID)
            .help(state == .unavailable ? VistaL10n.text("本次未取得可顯示的標籤；未查詢項目是否仍存在。"):state.label)
        // Do not intercept a row's gestures when there is no action or full name to show.
        Group {
            if !interactionSuppressed && (canShow || showingNames) {
                cell.contentShape(.hoverEffect,FinderTagHoverShape())
                    .hoverEffect(.highlight)
                    .highPriorityGesture(LongPressGesture(minimumDuration:0.6).onEnded { _ in showNames() })
                    .accessibilityAction(named:VistaL10n.text(settings.canAdd ? "顯示標籤操作":"顯示完整標籤")) {showNames()}
            } else {cell.allowsHitTesting(false)}
        }
        .onChange(of:interactionSuppressed) {_,paused in if paused {showingNames=false}}
        .popover(isPresented:$showingNames) {
            VStack(alignment:.trailing,spacing:0) {
                Button {showingNames=false} label: {
                    Text(VistaL10n.text("關閉")).font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal,12).frame(minWidth:44,minHeight:44)
                        .contentShape(.interaction,Rectangle())
                        .contentShape(.hoverEffect,Capsule())
                }.buttonStyle(.plain).hoverEffect(.highlight)
                    .padding(.top,12).padding(.trailing,18)
                    .accessibilityIdentifier("closeFinderTagMenu")
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        if !state.displayTags.isEmpty {
                            Text(VistaL10n.text("已加入")).font(.caption).foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("appliedFinderTagHeading")
                        }
                        if !state.displayTags.isEmpty {
                            BubbleLayout(spacing:10) {
                                ForEach(Array(state.displayTags.enumerated()),id:\.offset) {_,tag in
                                    let removable=settings.canAdd || capturedWrite != nil
                                    HStack(spacing:0) {
                                        Text(tag.name).font(.body)
                                            .padding(.leading,10).padding(.trailing,removable ? 0:10).padding(.vertical,5)
                                        if removable {
                                            removeChipButton(label:VistaL10n.text("移除標籤：%@",tag.name),
                                                             id:"removeFinderTag-"+tag.name) {
                                                edit(.remove(tag))
                                            }.disabled(writing || state == .failed)
                                        }
                                    }
                                    .overlay {Capsule().strokeBorder(Color.secondary.opacity(0.65),lineWidth:1).allowsHitTesting(false)}
                                }
                            }
                        }
                        if settings.canAdd || capturedWrite != nil || writing || writeError != nil {
                            Button(VistaL10n.text("新標籤"),systemImage:"plus") {
                                if !showingAddition,settings.canAdd {capturedWrite=settings.write}
                                showingAddition.toggle()
                            }.accessibilityIdentifier("revealFinderTagAddition").disabled(writing)
                            if showingAddition {
                                HStack {
                                    TextField(VistaL10n.text("輸入新標籤"),text:$requestedTag)
                                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("newFinderTag")
                                        .onSubmit{if let tag=FinderTagParser.newTag(requestedTag) {edit(.add(tag),manuallyEntered:true)}}
                                    Button(VistaL10n.text("加入")) {
                                        if let tag=FinderTagParser.newTag(requestedTag) {edit(.add(tag),manuallyEntered:true)}
                                    }.disabled(FinderTagParser.newTag(requestedTag)==nil).accessibilityIdentifier("saveNewFinderTag")
                                }
                                .disabled(writing || state == .failed)
                            }
                            candidateSection
                            if writing {ProgressView(VistaL10n.text("正在寫入標籤…"))}
                            if let error=writeError {Text(error).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("finderTagWriteError")}
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,18).padding(.top,8)
                }
                // Only inset the content; system scroll indicator gets the full viewport width.
                .scrollIndicators(.automatic,axes:.vertical)
                .frame(maxHeight:340)
                .accessibilityIdentifier("finderTagMenuScroll")
            }
            // Keep the bottom breathing room outside the scrolling content.
            .padding(.bottom,14).frame(width:460)
        }
    }
}

/// Keep the native gaze highlight inside the tag column without shrinking its long-press region.
private struct FinderTagHoverShape:Shape {
    func path(in rect:CGRect)->Path {
        let leading=min(CGFloat(4),rect.width/4)
        let divider=max(rect.minX,rect.maxX-BrowserColumnMetrics.tagDividerInset)
        let margin=min(BrowserColumnMetrics.tagHoverDividerClearance,(divider-rect.minX)/2)
        let left=min(rect.minX+leading,divider-margin)
        let bounds=CGRect(x:left,y:rect.minY,width:divider-margin-left,height:rect.height)
        return Capsule().path(in:bounds)
    }
}

/// The button draws a full-row hover effect, but its hit region excludes the actionable tag cell.
private struct BrowserFileHitShape:Shape {
    var excluding:Range<CGFloat>?
    func path(in rect:CGRect)->Path {
        guard let excluding else{return Path(rect)}
        let low=min(max(rect.minX+excluding.lowerBound,rect.minX),rect.maxX)
        let high=min(max(rect.minX+excluding.upperBound,rect.minX),rect.maxX)
        var result=Path()
        if low>rect.minX {result.addRect(CGRect(x:rect.minX,y:rect.minY,width:low-rect.minX,height:rect.height))}
        if high<rect.maxX {result.addRect(CGRect(x:high,y:rect.minY,width:rect.maxX-high,height:rect.height))}
        return result
    }
}

private struct BrowserFileButtonStyle:ButtonStyle {
    let hitShape:BrowserFileHitShape
    func makeBody(configuration:Configuration)->some View {
        configuration.label.opacity(configuration.isPressed ? 0.65:1)
            .contentShape(.interaction,hitShape)
            .contentShape(.hoverEffect,Capsule())
            .hoverEffect(.highlight)
    }
}

private struct ColumnHeaderButtonStyle:ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        configuration.label.opacity(configuration.isPressed ? 0.65:1).contentShape(.interaction,Capsule()).contentShape(.hoverEffect,Capsule()).hoverEffect(.highlight)
    }
}


private struct VistaAboutView:View {
    let version:String
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            List {
                Section {
                    Text("Vista").font(.title.bold())
                    Text(VistaL10n.text("Apple Vision Pro 的 VR 影片播放器。從 SMB 或本機資料夾選片，調整投影、左右眼排列與沉浸式播放控制。"))
                    Text(version).foregroundStyle(.secondary).accessibilityIdentifier("vistaAboutVersion")
                }
                Section(VistaL10n.text("隱私權與授權")) {
                    NavigationLink(VistaL10n.text("隱私權聲明")) { VistaBundledNotice(title:VistaL10n.text("隱私權聲明"),resource:"VistaPrivacy") }
                    NavigationLink(VistaL10n.text("播放元件授權")) { VistaBundledNotice(title:VistaL10n.text("播放元件授權"),resource:"VLCThirdPartyNotices") }
                    NavigationLink(VistaL10n.text("MKV 元件授權")) { VistaBundledNotice(title:VistaL10n.text("MKV 元件授權"),resource:"MKVThirdPartyNotices") }
                    NavigationLink("Apple Material") { VistaBundledNotice(title:"Apple Material",resource:"Apple-Stereo-LICENSE") }
                }
                Section {
                    Link(VistaL10n.text("Vista 首頁"),destination:URL(string:VistaL10n.isEnglish ? "https://peiyu66.github.io/Vista/README.en.html":"https://peiyu66.github.io/Vista/")!)
                    Link(VistaL10n.text("使用說明"),destination:URL(string:VistaL10n.isEnglish ? "https://peiyu66.github.io/Vista/docs/UserGuide.en.html":"https://peiyu66.github.io/Vista/docs/%E4%BD%BF%E7%94%A8%E8%AA%AA%E6%98%8E.html")!)
                    Link(VistaL10n.text("原始碼與開發文件"),destination:URL(string:"https://peiyu66.github.io/Vista/docs/development/開發文件入口.html")!)
                }
            }
            .navigationTitle(VistaL10n.text("關於 Vista"))
            .toolbar {ToolbarItem(placement:.confirmationAction) {Button(VistaL10n.text("完成")) {dismiss()}.accessibilityIdentifier("vistaAboutDone")}}
        }.safeAreaPadding(.bottom,24).frame(width:640,height:620)
    }
}

private struct VistaBundledNotice:View {
    let title:String
    let resource:String
    @State private var content:[VistaNoticeBlock]?
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                if let content {
                    ForEach(content) { block in
                        if let level=block.headingLevel {
                            Text(block.text).font(headingFont(level)).accessibilityAddTraits(.isHeader)
                        } else {
                            Text(block.text).font(.callout)
                        }
                    }
                } else {
                    Text(VistaL10n.text("正在讀取…")).font(.callout)
                }
            }.textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(24)
        }.navigationTitle(title)
        .environment(\.openURL,OpenURLAction {url in VistaNoticeLinks.allows(url) ? .systemAction : .discarded})
        .task(id:resource) {
            let localizedResource = VistaL10n.isEnglish && resource != "Apple-Stereo-LICENSE" ? resource+"-en" : resource
            guard let url=Bundle.main.url(forResource:localizedResource,withExtension:"txt"),
                  let text=try? String(contentsOf:url,encoding:.utf8) else {
                content=VistaNoticeLinks.blocks(VistaL10n.text("無法讀取聲明。可至 github.com/peiyu66/Vista 查閱。"),markdown:false);return
            }
            content=VistaNoticeLinks.blocks(text,markdown:resource == "VistaPrivacy")
        }
    }
    private func headingFont(_ level:Int)->Font {
        switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        default: .headline
        }
    }
}

// INPUT_PROBE_BEGIN
#if DEBUG || VISTA_DIAGNOSTICS
// INPUT_PROBE_CORE_BEGIN
import Foundation
// Non-observable bounded capture. The injected sink uses the existing asynchronous diagnostic writer; no gesture recognizers or timers.
@MainActor final class ShortcutInputMemoryProbe {
    static let shared = ShortcutInputMemoryProbe(sink:ShortcutInputLog.shared.persist)
    enum Kind:String,Codable { case changed, ended, inactive, rowDisappeared, scroll, cleared, editingChanged, browserDisappeared, captureStarted, captureStopped, orderResult, highlightActive }
    struct Context:Codable,Equatable {
        var row:Int
        var ordinal:Int
        var x:Double
        var y:Double
        var rowRect:[Double]
        var viewport:[Double]
        var offset:Double
        var contentHeight:Double
        var about:Bool
        var removing:Bool
        var playback:Bool
    }
    enum OrderOutcome:Int,Codable {case noInsertion=1,notEditing,storageUnavailable,savedChanged,savedUnchanged,saveFailed}
    struct OrderResult:Codable {let outcome:OrderOutcome;let from:Int;let requested:Int;let applied:Int}
    struct Event:Codable {
        var firstSequence:Int
        var lastSequence:Int
        var firstMS:Double
        var lastMS:Double
        var kind:Kind
        var row:Int
        var count:Int
        var firstContext:Context?
        var context:Context?
        var firstOffset:Double?
        var offset:Double?
        var order:OrderResult?
    }
    struct Report:Codable {
        let schema:Int
        let recording:Bool
        let observations:Int
        let discardedGroups:Int
        let aliasCapacityReached:Bool
        let events:[Event]
        let limits:String
    }
    private(set) var recording=false
    private(set) var events:[Event]=[]
    private(set) var observations=0
    private(set) var discardedGroups=0
    private(set) var aliasCapacityReached=false
    private var aliases:[UUID:Int]=[:]
    private var contexts:[Int:Context]=[:]
    private var started=0.0
    private let clock:()->Double
    private let capacity=128
    private let sink:@MainActor (Event)->Void
    private var persistedSequence=0
    init(clock:@escaping ()->Double = {ProcessInfo.processInfo.systemUptime},sink:@escaping @MainActor (Event)->Void = {_ in}) { self.clock=clock;self.sink=sink }
    func begin() {
        stop()
        events.removeAll(keepingCapacity:true);aliases.removeAll(keepingCapacity:true);contexts.removeAll(keepingCapacity:true)
        observations=0;discardedGroups=0;aliasCapacityReached=false;started=clock();persistedSequence=0;recording=true
        append(.captureStarted,row:0,context:nil,offset:nil)
    }
    func stop() {
        guard recording else{return}
        append(.captureStopped,row:0,context:nil,offset:nil);recording=false
    }
    func editing(_ active:Bool) {if active {if !recording {begin()}} else {stop()}}
    func order(id:UUID,outcome:OrderOutcome,from:Int,requested:Int,applied:Int) {
        guard recording else{return}
        let row=alias(id)
        append(.orderResult,row:row,context:contexts[row],offset:nil,order:OrderResult(outcome:outcome,from:from,requested:requested,applied:applied))
    }
    private func flushLast() {
        guard let last=events.last,last.lastSequence>persistedSequence else{return}
        sink(last);persistedSequence=last.lastSequence
    }
    private func alias(_ id:UUID)->Int {
        if let value=aliases[id] {return value}
        guard aliases.count<capacity else {aliasCapacityReached=true;return 0}
        let value=aliases.count+1;aliases[id]=value;return value
    }
    func input(_ kind:Kind,id:UUID,ordinal:Int,point:CGPoint,rect:CGRect?,viewport:CGSize,offset:Double,contentHeight:Double,about:Bool,removing:Bool,playback:Bool) {
        guard recording else{return}
        let row=alias(id)
        let context=Context(row:row,ordinal:ordinal,x:point.x,y:point.y,
            rowRect:rect.map{[$0.minX,$0.minY,$0.width,$0.height]} ?? [],
            viewport:[viewport.width,viewport.height],offset:offset,contentHeight:contentHeight,
            about:about,removing:removing,playback:playback)
        if row != 0 {contexts[row]=context}
        append(kind,row:row,context:context,offset:nil)
    }
    func highlight(_ active:Bool,id:UUID) {
        guard recording else{return}
        if active {let row=alias(id);append(.highlightActive,row:row,context:contexts[row],offset:nil)}
        else {lifecycle(.inactive,id:id)}
    }
    func lifecycle(_ kind:Kind,id:UUID) {
        guard recording,let row=aliases[id] else{return}
        // This is an observed inactive/disappear edge, never a claim of OS cancellation.
        append(kind,row:row,context:contexts[row],offset:nil)
    }
    func scroll(offset:Double) {
        guard recording else{return}
        append(.scroll,row:0,context:nil,offset:offset)
    }
    func boundary(_ kind:Kind,active:UUID?=nil) {
        guard recording else{return}
        let row=active.flatMap{aliases[$0]} ?? 0
        append(kind,row:row,context:contexts[row],offset:nil)
    }
    private func append(_ kind:Kind,row:Int,context:Context?,offset:Double?,order:OrderResult?=nil) {
        observations += 1
        let ms=(clock()-started)*1000
        // Compress only consecutive updates. Start/end/inactive boundaries stay separate.
        if (kind == .changed || kind == .scroll),var last=events.last,last.kind==kind,last.row==row {
            last.lastSequence=observations;last.lastMS=ms;last.count += 1;last.context=context;last.offset=offset
            events[events.count-1]=last;return
        }
        flushLast()
        if events.count==capacity {events.removeFirst();discardedGroups += 1}
        events.append(Event(firstSequence:observations,lastSequence:observations,firstMS:ms,lastMS:ms,kind:kind,row:row,count:1,firstContext:context,context:context,firstOffset:offset,offset:offset,order:order))
        if kind != .changed && kind != .scroll {flushLast()}
    }
    func snapshot()->String {
        let report=Report(schema:1,recording:recording,observations:observations,discardedGroups:discardedGroups,aliasCapacityReached:aliasCapacityReached,events:events,
            limits:"Observed SwiftUI callbacks only. inactive is not proof of cancellation; onEnded ordering may vary. Missing callbacks cannot count attempted pinches or identify the winning recognizer. Context at inactive/disappear is the last input sample, not a fresh geometry measurement. Consecutive changed/scroll updates retain only first/last samples and count. Diagnostic sink persists completed groups asynchronously; an unflushed tail or pending writes can be lost at process exit. Gaze focus and unreported physical pinch attempts are unknown.")
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        guard let data=try? encoder.encode(report),let text=String(data:data,encoding:.utf8) else{return "Snapshot encoding failed"}
        return text
    }
}
// INPUT_PROBE_CORE_END
@MainActor final class ShortcutInputLog {
    static let shared=ShortcutInputLog()
    private let writer:LifecycleDiagnostics
    private var capture=0
    init(directory:URL=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("VistaShortcutDiagnostics",isDirectory:true)) {
        writer=LifecycleDiagnostics(directory:directory,mirror:false,criticalDurability:false)
    }
    func persist(_ e:ShortcutInputMemoryProbe.Event) {
        if e.kind == .captureStarted {capture += 1}
        let kinds:[ShortcutInputMemoryProbe.Kind]=[.changed,.ended,.inactive,.rowDisappeared,.scroll,.cleared,.editingChanged,.browserDisappeared,.captureStarted,.captureStopped,.orderResult,.highlightActive]
        var f:[LifecycleField:Double]=[.scope:212,.capture:Double(capture),.inputKind:Double(kinds.firstIndex(of:e.kind)!+1),.row:Double(e.row),.firstSequence:Double(e.firstSequence),.lastSequence:Double(e.lastSequence),.firstMS:e.firstMS,.lastMS:e.lastMS,.sampleCount:Double(e.count)]
        if let v=e.firstOffset {f[.firstOffset]=v};if let v=e.offset {f[.offset]=v}
        if let c=e.context {
            f[.ordinal]=Double(c.ordinal);f[.inputX]=c.x;f[.inputY]=c.y;f[.offset]=c.offset;f[.contentHeight]=c.contentHeight
            f[.about]=c.about ? 1:0;f[.removing]=c.removing ? 1:0;f[.playback]=c.playback ? 1:0
            if c.rowRect.count==4 {f[.rowX]=c.rowRect[0];f[.rowY]=c.rowRect[1];f[.rowWidth]=c.rowRect[2];f[.rowHeight]=c.rowRect[3]}
            if c.viewport.count==2 {f[.viewportWidth]=c.viewport[0];f[.viewportHeight]=c.viewport[1]}
        }
        if let c=e.firstContext {f[.firstX]=c.x;f[.firstY]=c.y;f[.firstOffset]=c.offset}
        if let o=e.order {f[.orderOutcome]=Double(o.outcome.rawValue);f[.fromOrdinal]=Double(o.from);f[.requestedOrdinal]=Double(o.requested);f[.appliedOrdinal]=Double(o.applied)}
        // 0 means unavailable, never "not focused" or "no attempt".
        f[.gazeObservable]=0;f[.physicalAttemptObservable]=0
        f[.handleFrame]=44;f[.targetDiameter]=36;f[.targetInset]=4
        writer.record(.shortcutInput,f)
    }
}

#endif
// INPUT_PROBE_END
