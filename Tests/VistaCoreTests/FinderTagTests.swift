import Foundation
import Testing
import AMSMB2
@testable import VistaCore
@testable import VistaSMB

struct FinderTagTests {
    func plist(_ value:Any)throws->Data {try PropertyListSerialization.data(fromPropertyList:value,format:.binary,options:0)}
    @Test func parsesNamesAndColorsForAccessibleInitials()throws {
        let state=FinderTagParser.parse(try plist(["Private A\n6","Private B\n4","Private C","Private D\n6"]))
        #expect(state.colors == [6,4,0]);#expect(state.label == "Private A、Private B、Private C、Private D")
        #expect(state.displayTags.map(\.initial) == ["P","P","P","P"])
        #expect(FinderTagParser.parse(try plist([String]())) == .loaded([]))
    }
    @Test func rejectsMalformedOversizedAndUnexpectedTypes()throws {
        for value:Any in [["bad\n9"],["bad\n1\n2"],[""],Array(repeating:"tag",count:33),["key":"value"],[1,2]] {
            #expect(FinderTagParser.parse(try plist(value)) == .invalid)
        }
        #expect(FinderTagParser.parse(Data(repeating:0,count:20_000)) == .invalid)
        let good=try plist(["tag\n2"])
        for count in 0..<good.count {#expect(FinderTagParser.parse(good.prefix(count)) == .invalid)}
        var bad=good;bad.replaceSubrange((bad.count-24)..<(bad.count-16),with:Array(repeating:UInt8(255),count:8))
        #expect(FinderTagParser.parse(bad) == .invalid)
    }
    @Test func appendsWithoutRewritingExistingTagStringsOrColorChoices() throws {
        let original=["Pink\n2","無色","Pink\n2","Orange\n6"]
        let new=try #require(FinderTagParser.newTag("待看"))
        let next=try #require(try FinderTagParser.adding(new,to:try plist(original)))
        #expect(try PropertyListSerialization.propertyList(from:next,options:[],format:nil) as? [String] == original+["待看\n0"])
        let orange=FinderTag(name:"orange",color:0)
        #expect(try FinderTagParser.adding(orange,to:next) == nil)
        let fromMissing=try #require(try FinderTagParser.adding(FinderTag(name:"Orange",color:6),to:nil))
        #expect(FinderTagParser.parse(fromMissing) == .loaded([FinderTag(name:"Orange",color:6)]))
    }
    @Test func refusesToOverwriteUnknownTagDataOrAddBeyondLimits() throws {
        let tag=FinderTag(name:"test",color:0)
        #expect(throws: FinderTagParser.AdditionFailure.invalidExistingTags) {try FinderTagParser.adding(tag,to:Data())}
        #expect(throws: FinderTagParser.AdditionFailure.tooManyTags) {
            try FinderTagParser.adding(tag,to:try plist((0..<32).map{"tag-\($0)"}))
        }
        #expect(FinderTagParser.newTag("   ") == nil)
        #expect(FinderTagParser.newTag("bad\n5") == nil)
        #expect(FinderTagParser.newTag(String(repeating:"森",count:200)) == nil)
    }
    @Test func macOSReadsNewAndExistingTagsFromTheGeneratedMetadata() throws {
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".mp4")
        defer {try? FileManager.default.removeItem(at:file)}
        let video=Data([1,2,3,4])
        try video.write(to:file)
        for initial in [nil,try plist(["已看\n6"])] {
            let bytes=try #require(try FinderTagParser.adding(FinderTag(name:"待看",color:0),to:initial))
            let result=file.withUnsafeFileSystemRepresentation { path in
                bytes.withUnsafeBytes { buffer in
                    setxattr(path!,"com.apple.metadata:_kMDItemUserTags",buffer.baseAddress,buffer.count,0,XATTR_NOFOLLOW)
                }
            }
            try #require(result==0)
            let uncached=URL(fileURLWithPath:file.path)
            let read=try uncached.resourceValues(forKeys:[.tagNamesKey]).tagNames
            #expect(Set(read ?? []) == (initial == nil ? Set(["待看"]):Set(["已看","待看"])))
            #expect(try Data(contentsOf:file)==video)
        }
    }
    @Test func writeErrorsNeverTreatDeniedOrUncertainAsEmpty() {
        #expect(SMBDirectoryProvider.finderTagWriteFailure(SMB2OperationFailure(origin:.response,posixCode:EACCES)) == .denied)
        #expect(SMBDirectoryProvider.finderTagWriteFailure(SMB2OperationFailure(origin:.response,posixCode:ENOTSUP)) == .unsupported)
        #expect(SMBDirectoryProvider.finderTagWriteFailure(SMB2OperationFailure(origin:.response,posixCode:EACCES,ntStatus:0xC0000043)) == .failed)
        #expect(SMBDirectoryProvider.finderTagWriteFailure(SMB2Manager.FinderTagStreamFailure.unconfirmed) == .unconfirmed)
    }
    @Test func pickerIncludesCurrentDirectoryNamesEvenWithConflictingColorsAndBoundedHistory() {
        let extra=(0..<530).map{FinderTag(name:"目前 \($0)",color:0)}
        let actual=FinderTag.additionSuggestions(
            current:extra+[FinderTag(name:"旅行",color:0),FinderTag(name:"旅行",color:2),
                           FinderTag(name:"旅行",color:6),FinderTag(name:"待看",color:0)],
            remembered:[FinderTag(name:"旅行",color:7),FinderTag(name:"先前讀到",color:3)],
            alreadyApplied:[FinderTag(name:"待看",color:6)])
        #expect(actual.count == 532)
        #expect(actual.filter{$0.name=="旅行"} == [FinderTag(name:"旅行",color:2)])
        #expect(actual.contains(FinderTag(name:"目前 529",color:0)))
        #expect(actual.contains(FinderTag(name:"先前讀到",color:3)))
        #expect(!actual.contains{$0.name=="待看"})
    }
    @Test func removalPreservesOtherTagsAndHasNoTruncationWindow() throws {
        let kept=FinderTag(name:"舊標籤",color:6), remove=FinderTag(name:"合成測試",color:0)
        let both=try plist(["舊標籤\n6","合成測試\n0","合成測試\n2"])
        let removed=try #require(try FinderTagParser.editing(.remove(remove),in:both))
        #expect(removed.count == both.count)
        #expect(FinderTagParser.parse(removed) == .loaded([kept]))
        #expect(try PropertyListSerialization.propertyList(from:removed,options:[],format:nil) as? [String] == ["舊標籤\n6"])
        let nowEmpty=try #require(try FinderTagParser.editing(.remove(kept),in:removed))
        #expect(nowEmpty.count == both.count)
        #expect(FinderTagParser.parse(nowEmpty) == .loaded([]))
        #expect(try FinderTagParser.editing(.remove(kept),in:nil) == nil)
        let typed=try #require(FinderTagParser.newTag(" 再加入無色中文 "))
        let added=try #require(try FinderTagParser.editing(.add(typed),in:nowEmpty))
        #expect(FinderTagParser.parse(added) == .loaded([typed]))
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".mp4")
        defer {try? FileManager.default.removeItem(at:file)}
        let video=Data([0x12,0x34,0xab,0xcd]);try video.write(to:file)
        for (attribute, names) in [(removed,["舊標籤"]),(nowEmpty,[]),(added,["再加入無色中文"])] {
            let result=file.withUnsafeFileSystemRepresentation { path in
                attribute.withUnsafeBytes { buffer in
                    setxattr(path!,"com.apple.metadata:_kMDItemUserTags",buffer.baseAddress,buffer.count,0,XATTR_NOFOLLOW)
                }
            }
            try #require(result==0)
            let uncached=URL(fileURLWithPath:file.path)
            #expect(try uncached.resourceValues(forKeys:[.tagNamesKey]).tagNames ?? [] == names)
            #expect(try Data(contentsOf:file)==video)
        }
    }
    func entry(_ name:String,_ state:FinderTagState)->FileEntry {var value=FileEntry(name,.video);value.finderTags=state;return value}
    @Test func nameSortIsStableAndErrorsAreNeverEmpty() {
        let red=FinderTagState.loaded([FinderTag(name:"r",color:6)])
        let blue=FinderTagState.loaded([FinderTag(name:"b",color:4)])
        let mixed=FinderTagState.loaded([FinderTag(name:"b",color:4),FinderTag(name:"r",color:6)])
        let entries=[entry("blue",blue),entry("red",red),entry("mixed",mixed),entry("none",.loaded([])),entry("denied",.denied),entry("missing",.unavailable)]
        #expect(DirectorySort(field:.tags).sorted(entries).map(\.name)==["blue","mixed","red","none","missing","denied"])
        #expect(DirectorySort(field:.tags,ascending:false).sorted(entries).map(\.name)==["red","mixed","blue","none","missing","denied"])
        #expect(FinderTagState.unavailable.label != FinderTagState.loaded([]).label)
    }
    @Test func tenThousandEntriesRetainStableOrder() {
        let rows=(0..<10_000).map {entry(String(format:"%05d",$0),.loaded([FinderTag(name:"synthetic",color:$0%8)]))}
        let start=Date();let sorted=DirectorySort(field:.tags).sorted(rows)
        #expect(Set(sorted.map(\.id)).count==10_000)
        #expect(sorted.map(\.id) == rows.map(\.id))
        print("SYNTHETIC_TAG_SORT_10000_MS",Date().timeIntervalSince(start)*1000)
    }
    @Test func transportErrorsStayDistinct() {
        #expect(SMBDirectoryProvider.tagFailure(POSIXError(.ENOENT)) == .unavailable)
        #expect(SMBDirectoryProvider.tagFailure(POSIXError(.ENOTSUP)) == .unsupported)
        #expect(SMBDirectoryProvider.tagFailure(POSIXError(.EACCES)) == .denied)
        #expect(SMBDirectoryProvider.tagFailure(POSIXError(.EIO)) == .failed)
        #expect(SMBDirectoryProvider.tagFailure(URLError(.timedOut)) == .failed)
    }
    @Test func blankStatesDoNotEraseErrorMeaning() {
        #expect(FinderTagState.loaded([]).isVisuallyEmpty)
        #expect(FinderTagState.unavailable.isVisuallyEmpty)
        #expect(FinderTagState.loaded([]) != .unavailable)
        for state:FinderTagState in [.unsupported,.denied,.invalid,.failed,.loaded([FinderTag(name:"none",color:0)])] {#expect(!state.isVisuallyEmpty)}
    }
    @Test func initialsPreserveGraphemesAndFullNameSorting()throws {
        let state=FinderTagParser.parse(try plist(["Yellow\n0","Orange\n0","旅行\n0","旅遊\n6","👩🏽‍💻工作\n0","éclair\n4"]))
        #expect(Set(state.displayTags.map(\.initial)) == Set(["Y","O","旅","👩🏽‍💻","é"]))
        #expect(state.displayTags.filter{$0.initial == "旅"}.count==2)
        let rows=[entry("z",.loaded([FinderTag(name:"Office",color:6)])),entry("a",.loaded([FinderTag(name:"Orange",color:0)]))]
        #expect(DirectorySort(field:.tags).sorted(rows).map(\.name)==["z","a"])
        #expect(DirectorySort(field:.tags,ascending:false).sorted(rows).map(\.name)==["a","z"])
        let reversed=FinderTagState.loaded(state.displayTags.reversed())
        #expect(state.sortNames == reversed.sortNames)
    }
    @Test func compareInMemorySortCosts() {
        for count in [1_000,5_000,10_000] {
            let rows=(0..<count).map {index -> FileEntry in
                var row=FileEntry(String(format:"%05d",index),.video,modifiedAt:Date(timeIntervalSince1970:Double(count-index)))
                row.finderTags = .loaded([FinderTag(name:"synthetic",color:index%8)]);return row
            }
            for field in [DirectorySort.Field.modified,.tags] {
                let start=Date();let sorted=DirectorySort(field:field).sorted(rows)
                let ms=Date().timeIntervalSince(start)*1000
                #expect(sorted.count==count)
                print("SYNTHETIC_IN_MEMORY_SORT",count,field.rawValue,ms)
            }
        }
    }
    @Test func initiallyBlankDoesNotMeanProcessed() {
        for state:FinderTagState in [.notLoaded,.loading] {
            #expect(state.isVisuallyEmpty);#expect(!state.isResolvedForSorting)
        }
        #expect(FinderTagState.unavailable.isResolvedForSorting)
        #expect(!FinderTagState.unavailable.isConfirmed)
        let rows=[entry("b",.loaded([])),entry("a",.unavailable),entry("c",.loaded([]))]
        for ascending in [true,false] {#expect(DirectorySort(field:.tags,ascending:ascending).sorted(rows).map(\.name)==["b","c","a"])}
    }
    @Test func normalizedCombinationsIgnoreReadOrderButKeepFullNames() {
        let names=["Yellow","Orange","Office","旅行","旅遊","éclair"]
        let a=FinderTagState.loaded(names.map{FinderTag(name:$0,color:0)})
        let b=FinderTagState.loaded(names.reversed().map{FinderTag(name:$0.precomposedStringWithCanonicalMapping,color:6)})
        #expect(a.sortNames==b.sortNames)
        #expect(a.displayTags.map(\.name)==b.displayTags.map(\.name))
        #expect(a.displayTags.filter{$0.initial=="O"}.map(\.name)==["Office","Orange"])
        let rows=[entry("z",a),entry("a",b),entry("m",.loaded([FinderTag(name:"Other",color:0)]))]
        for ascending in [true,false] {
            let result=DirectorySort(field:.tags,ascending:ascending).sorted(rows).map(\.name)
            #expect(abs(result.firstIndex(of:"a")!-result.firstIndex(of:"z")!)==1)
        }
    }
    actor RequestCount {var streams=0;func read()throws->Data {streams += 1;throw POSIXError(.ENOENT)}}
    @Test func fiveThousandMissingStreamsUseOneAttemptEach()async {
        let counter=RequestCount()
        for _ in 0..<5_000 {
            let result=await SMBDirectoryProvider.readTagMetadata {try await counter.read()}
            #expect(result == .unavailable)
        }
        #expect(await counter.streams==5_000)
        print("SYNTHETIC_MISSING_STREAM_ATTEMPTS",await counter.streams)
        #expect(await SMBDirectoryProvider.readTagMetadata {throw POSIXError(.EACCES)} == .denied)
        #expect(await SMBDirectoryProvider.readTagMetadata {throw URLError(.networkConnectionLost)} == .failed)
        #expect(await SMBDirectoryProvider.readTagMetadata {Data([0,1])} == .invalid)
    }
    actor Counter {var active=0;var maximum=0;func enter(){active+=1;maximum=max(maximum,active)};func leave(){active-=1}}
    @Test func cancellationKeepsAdmissionUntilReadDrains()async throws {
        let gate=SMBTagAdmission(),counter=Counter()
        let first=Task {try await gate.read {await counter.enter();try? await Task.sleep(for:.milliseconds(120));await counter.leave();return .loaded([])}}
        while await counter.active==0 {try await Task.sleep(for:.milliseconds(1))}
        first.cancel()
        let second=Task {try await gate.read {await counter.enter();await counter.leave();return .unsupported}}
        do {_ = try await first.value;Issue.record("cancelled result published")}catch is CancellationError {}catch {Issue.record("unexpected error")}
        #expect(try await second.value == .unsupported);#expect(await counter.maximum==1);#expect(await counter.active==0)
    }
}

struct FinderTagHistoryTests {
    private let original=FinderTag(name:"Orange",color:6)
    private let alias=FinderTag(name:"orange",color:2)

    @Test func keepsReadNamesAfterAnEmptyScanAndAnotherLaunch() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let source=UUID(), other=UUID(), s=FinderTagHistoryStore(directory:dir)
        var history=try s.load(for:source)
        let firstRead=history.remember([original]);#expect(firstRead)
        let nothingRead=history.remember([]);#expect(!nothingRead)
        try s.save(history,for:source)
        history=try FinderTagHistoryStore(directory:dir).load(for:source)
        #expect(history.suggestions(current:[],excluding:[]) == [original])
        #expect(history.suggestions(current:[],excluding:[alias]).isEmpty)
        #expect(try s.load(for:other).suggestions(current:[],excluding:[]).isEmpty)
    }

    @Test func suppressionSurvivesRescanAndRestartUntilExplicitReaddition() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let source=UUID(),store=FinderTagHistoryStore(directory:dir)
        var h=FinderTagHistory()
        h.remember([original])
        h.forget(alias)
        try store.save(h,for:source)
        h=try store.load(for:source)
        let rescanned=h.remember([original,alias]);#expect(!rescanned)
        #expect(h.suggestions(current:[original,alias],excluding:[]).isEmpty)
        let added=h.remember([original],explicitlyAdded:alias);#expect(added)
        #expect(h.suggestions(current:[],excluding:[]) == [original])
    }

    @Test func doesNotTreatCorruptHistoryAsNew() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let source=UUID(),store=FinderTagHistoryStore(directory:dir)
        try store.save(FinderTagHistory(),for:source)
        try Data("invalid".utf8).write(to:dir.appendingPathComponent(source.uuidString+".json"))
        #expect(throws: DecodingError.self) {try store.load(for:source)}
    }
}
