import Foundation

#if DEBUG || VISTA_DIAGNOSTICS
/// Observations only. No decoder callbacks are provided by AVPlayer's pull-output API.
/// Correlation identifies byte reads, never compressed samples or decoded frames.
public enum MP4SeekDiagnosticContext {
    @TaskLocal public static var trace: MP4SeekDiagnostics?
}

public final class MP4SeekDiagnostics: @unchecked Sendable {
    public enum Stage: Int, Sendable, Hashable {
        case entered=1, seekIssued, seekAwaitReturned, outputAvailable, copyStarted, copyReturned
        case frameDelivered, presentationNotified, terminal, closingState
        case readChunkLimit=11
        case earlyPlayCommand=12, seekCompletionCallback, pendingOutputProbe, pendingOutputAvailable
        case bridgeStarted=20, bridgeReturned, bridgeResponded, bridgeFailed, initialBridge, initialRequest
        case sourceStarted=30, sourceReturned, sourceFailed, initialSource
        case cacheSelection=40, wrapperReturned, wrapperCancelled, wrapperFailed, initialQueuedWork, cacheSpan
        case smbStarted=50, smbReturned, smbFailed
    }
    /// Independent from ordinary playback/gesture journals. Four 1 MiB files,
    /// existing 7-day retention. No per-row fsync, OSLog mirror or player wait.
    public static let writer = LifecycleDiagnostics(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VistaMP4SeekDiagnostics", isDirectory: true),
        fileLimit: 1_048_576, pendingLimit: 256, mirror: false, criticalDurability: false)
    public static let detailLimit = 2048
    private let lock=NSLock(), writer:LifecycleDiagnostics
    public let id:UInt64, epoch:Int
    private var closed=false, count=0, suppressed=0
    private var stages:Set<Stage>=[]
    public var wantsDetail:Bool {
        #if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
        return false
        #else
        lock.lock();defer{lock.unlock()};return !closed && count<Self.detailLimit
        #endif
    }
    public init(epoch:Int, target:Double, sourceKind:Int, writer:LifecycleDiagnostics = MP4SeekDiagnostics.writer) {
        self.writer=writer;self.epoch=epoch;id=writer.nextID()
        record(.entered,fields:[.seekTarget:target,.sourceKind:Double(sourceKind)],boundary:true)
    }
    /// Fixed boundary rows are reserved separately from per-seek detail admission.
    /// Timestamp is taken at the call site; JSON encoding/writing runs off the player.
    public func record(_ stage:Stage, fields:[LifecycleField:Double]=[:],
                       correlation:PlaybackReadCorrelation?=nil, boundary:Bool=false) {
        #if !(VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258)
        let at=ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard !closed else{lock.unlock();return}
        if boundary {
            guard stages.insert(stage).inserted else{lock.unlock();return}
        } else {
            guard count<Self.detailLimit else{suppressed+=1;lock.unlock();return}
            count+=1
        }
        var v=fields
        v[.trace]=Double(id);v[.epoch]=Double(epoch);v[.phase]=Double(stage.rawValue)
        v[.nativeClock]=at;v[.diagnosticCount]=Double(count);v[.diagnosticSuppressed]=Double(suppressed)
        if let c=correlation {v[.bridgeID]=Double(c.bridge);v[.request]=Double(c.request);v[.chunkID]=Double(c.chunk);v[.readSeekEpoch]=Double(c.seek)}
        // Serialize admission and close: no detail can be enqueued after terminal.
        writer.record(.mp4Seek,v,priority:boundary)
        lock.unlock()
        #endif
    }
    /// reason: 1 presentation notification, 2 superseded, 3 stopped, 4 cancelled.
    /// Terminal is an observation boundary, not proof outstanding reads drained.
    public func close(_ reason:Int) {
        #if !(VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258)
        lock.lock();defer{lock.unlock()}
        guard !closed else{return};closed=true
        writer.record(.mp4Seek,[.trace:Double(id),.epoch:Double(epoch),.phase:Double(Stage.terminal.rawValue),
            .detail:Double(reason),.nativeClock:ProcessInfo.processInfo.systemUptime,
            .diagnosticCount:Double(count),.diagnosticSuppressed:Double(suppressed)])
        #endif
    }
    public static func rangeFields(_ range:Range<UInt64>) -> [LifecycleField:Double] {
        [.rangeLower:Double(range.lowerBound),.rangeUpper:Double(range.upperBound)]
    }
    /// Relative geometry against the full current cache union. Empty cache is not
    /// mislabeled a hole. No filename, payload or persistent media identifier.
    public static func cacheFields(range:Range<UInt64>, spans:[Range<UInt64>]) -> [LifecycleField:Double] {
        var v=rangeFields(range)
        let sorted=spans.filter{!$0.isEmpty}.sorted{$0.lowerBound<$1.lowerBound}
        guard let lo=sorted.first?.lowerBound,let hi=sorted.map(\.upperBound).max() else {
            v[.cacheEmpty]=1;v[.cacheOverlapBytes]=0;return v
        }
        var cursor=range.lowerBound,overlap:UInt64=0
        for s in sorted {
            let a=max(cursor,s.lowerBound),b=min(range.upperBound,s.upperBound)
            if b>a {overlap+=b-a;cursor=b}
        }
        let before=range.lowerBound<lo ? min(range.upperBound,lo)-range.lowerBound:0
        let after=range.upperBound>hi ? range.upperBound-max(range.lowerBound,hi):0
        v[.cacheEmpty]=0;v[.cacheMin]=Double(lo);v[.cacheMax]=Double(hi)
        v[.cacheBeforeBytes]=Double(before);v[.cacheAfterBytes]=Double(after)
        v[.cacheHoleBytes]=Double(range.upperBound-range.lowerBound-overlap-before-after)
        v[.cacheOverlapBytes]=Double(overlap);return v
    }
    public func work(_ stage:Stage,_ w:PlaybackRangeDiagnostics.Work) {
        var v:[LifecycleField:Double]=[.sourceCallID:Double(w.id),.sourceCallKind:Double(w.kind.rawValue),.queuedAt:w.queued,
            .selectedCacheBytes:Double(w.selectedBytes),.available:w.selectionObserved ? 1:0]
        if let r=w.range{v[.rangeLower]=Double(r.lower);v[.rangeUpper]=Double(r.upper)}
        if let t=w.started{v[.startedAt]=t};if let t=w.finished{v[.finishedAt]=t}
        if let n=w.usedCachedBytes{v[.usedCacheBytes]=Double(n)};if let n=w.bytes{v[.bytes]=Double(n)}
        if let r=w.result{v[.outcome]=Double(r.rawValue)}
        v[.generation]=Double(w.generation)
        if let t=w.callStarted{v[.sampledStart]=t}
        if let t=w.callFinished{v[.durationMS]=(t-(w.callStarted ?? t))*1000}
        record(stage,fields:v,correlation:w.correlation)
    }
    public func completed(_ w:PlaybackRangeDiagnostics.Work) {
        work(w.result == .returned ? .wrapperReturned : w.result == .cancelled ? .wrapperCancelled : .wrapperFailed,w)
    }
}
#endif

#if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
/// One bounded summary of a manual drag. Time is monotonic and measured from
/// release, not from the play clock. No video identity, paths or samples.
public final class SeekLatency258: @unchecked Sendable {
    public enum Mark {case issued, firstDemand, nativeCallback, engineReturn, firstFrame, targetFrame, renderer}
    public enum End:Int {case observed=1,superseded,stopped,failed,deadline}
    public static let slowMS=350.0
    private static let journal=LifecycleDiagnostics(
        directory:FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("VistaSeekLatency260",isDirectory:true),
        fileLimit:524_288,pendingLimit:128,mirror:false,criticalDurability:false)
    private let lock=NSLock()
    private let start:Double
    private var fields:[LifecycleField:Double]
    private var closed=false
    private var demands: [UInt64:Double]=[:]
    private var demandSpans:[(Double,Double)]=[]
    private var reads:[(Double,Double)]=[]
    private var activeReads=Set<Double>()
    private var responses:[(Double,Int)]=[]
    private var overflow=false
    private let emit:@Sendable ([LifecycleField:Double])->Void

    public init(start:Double,raw:Double,target:Double,indexState:Int,snap:Bool,source:Int,container:Int,paused:Bool,
                emit:(@Sendable ([LifecycleField:Double])->Void)?=nil) {
        self.start=start
        fields=[.seekRawTarget:raw,.seekTarget:target,.seekIndexState:Double(indexState),.seekSnapped:snap ? 1:0,
                .sourceKind:Double(source),.seekContainer:Double(container),.paused:paused ? 1:0,.seekDeliveredBytes:0]
        self.emit=emit ?? { Self.journal.record(.seekLatency258,$0,priority:true) }
    }
    public func mark(_ mark:Mark,at:Double=ProcessInfo.processInfo.systemUptime,value:Double?=nil) {
        lock.lock();defer{lock.unlock()}
        guard !closed,at.isFinite,at>=start else{return}
        let key:LifecycleField
        switch mark {
        case .issued:key = .seekIssueMS
        case .firstDemand:key = .seekFirstReadMS
        case .nativeCallback:key = .seekCallbackMS
        case .engineReturn:key = .seekEngineMS
        case .firstFrame:key = .seekFirstFrameMS
        case .targetFrame:key = .seekTargetFrameMS
        case .renderer:key = .seekRendererMS
        }
        guard fields[key]==nil else{return}
        fields[key]=(at-start)*1_000
        if let value,value.isFinite {
            switch mark {
            case .nativeCallback:fields[.seekCallbackSuccess]=value
            case .firstFrame:fields[.seekFirstPTS]=value
            case .targetFrame:fields[.framePTS]=value
            default:break
            }
        }
    }
    /// Responses belong to requests admitted under this trace. Reads starting
    /// before it are not counted as newly admitted work in this sample.
    public func response(bytes:Int,at:Double=ProcessInfo.processInfo.systemUptime) {
        lock.lock();defer{lock.unlock()}
        guard !closed,at.isFinite,at>=start,fields[.seekTargetFrameMS]==nil,bytes>0 else{return}
        let ms=(at-start)*1_000
        if fields[.seekFirstResponseMS]==nil {fields[.seekFirstResponseMS]=ms}
        fields[.seekLastResponseMS]=ms
        fields[.seekDeliveredBytes,default:0]+=Double(bytes)
        if responses.count<2048 {responses.append((ms,bytes))} else {overflow=true}
    }
    public func trackSubmittedTime(value:Int64,timescale:Int32) {
        lock.lock();defer{lock.unlock()}
        guard !closed,timescale>0,abs(Double(value))<=9_007_199_254_740_992 else{return}
        fields[.seekMediaTick]=Double(value);fields[.seekMediaTimescale]=Double(timescale)
    }
    public func recordOrdinaryFallback(_ position:Double) {
        lock.lock();defer{lock.unlock()}
        guard !closed,position.isFinite else{return}
        fields[.seekTarget]=position;fields[.seekSnapped]=0
    }
    public func demand(_ id:UInt64,active:Bool,at:Double=ProcessInfo.processInfo.systemUptime) {
        lock.lock();defer{lock.unlock()}
        guard !closed,fields[.seekTargetFrameMS]==nil,at>=start,at.isFinite else{return}
        let mark=(at-start)*1000
        if active { if demands.count<32 {demands[id]=mark} else {overflow=true} }
        else if let begin=demands.removeValue(forKey:id) {
            if demandSpans.count<2048 {demandSpans.append((begin,mark))} else {overflow=true}
        }
    }
    public func beginRead(at:Double) {
        lock.lock();defer{lock.unlock()}
        guard !closed,fields[.seekTargetFrameMS]==nil,at>=start,at.isFinite else{return}
        activeReads.insert(at)
    }
    public func endRead(started:Double,at:Double=ProcessInfo.processInfo.systemUptime) {
        lock.lock();defer{lock.unlock()}
        guard !closed,activeReads.remove(started) != nil,at>=started,at.isFinite else{return}
        if reads.count<2048 {reads.append(((started-start)*1000,(at-start)*1000))} else {overflow=true}
    }
    private static func union(_ spans:[(Double,Double)],in a:Double,_ b:Double)->Double {
        guard b>a else{return 0}
        var end=a,total=0.0
        for (l,h) in spans.sorted(by:{$0.0<$1.0}) {
            let lower=max(end,l),upper=min(b,h)
            if upper>lower {total+=upper-lower;end=upper}
        }
        return total
    }
    public func hasFrameAndRenderer()->Bool {
        lock.lock();defer{lock.unlock()}
        return fields[.seekTargetFrameMS] != nil && fields[.seekRendererMS] != nil
    }
    public func finish(_ reason:End,at:Double=ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        guard !closed else{lock.unlock();return}
        closed=true
        let frame=fields[.seekTargetFrameMS]
        let renderer=fields[.seekRendererMS]
        let elapsed=frame.map{max($0,renderer ?? $0)} ?? (at-start)*1_000
        fields[.durationMS]=elapsed
        fields[.outcome]=Double(reason.rawValue)
        if overflow {fields[.seekTimelineOverflow]=1}
        if !overflow,fields[.seekFirstReadMS] != nil,
           let issued=fields[.seekIssueMS],let callback=fields[.seekCallbackMS],let frame,
           callback>=issued,frame>=callback {
            let coverage=demandSpans+demands.values.map{($0,frame)}
            let reading=reads+activeReads.map{(($0-start)*1000,frame)}
            fields[.seekReadSpanBeforeCallbackMS]=Self.union(reading,in:issued,callback)
            fields[.seekReadSpanAfterCallbackMS]=Self.union(reading,in:callback,frame)
            fields[.seekNoDemandAfterCallbackMS]=max(0,frame-callback-Self.union(coverage,in:callback,frame))
            fields[.seekAfterCallbackBytes]=Double(responses.lazy.filter{$0.0>=callback && $0.0<=frame}.reduce(0){$0+$1.1})
        }
        let record=fields
        lock.unlock()
        // No synthetic renderer time; flat playback can lack a renderer notice.
        if elapsed>=Self.slowMS || reason == .failed {emit(record)}
    }
}
#endif
