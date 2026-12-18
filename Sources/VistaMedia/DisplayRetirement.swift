#if os(visionOS) || VISTA_DISPLAY_RETIREMENT_TEST
import Foundation

enum DisplayRetirementMode {
    case all, baseline
    var cleansRenderer:Bool {self == .all}
    var releasesUpstream:Bool {self == .all}
    static let selected:Self = .all
}

/// Scalar witness of existing backend cleanup. It never invokes stop/close itself.
@MainActor final class DisplayRetirementWitness {
    enum State:Int64 {case notOpened=0,waiting=1,closed=2,failed=3}
    private(set) var state=State.notOpened
    private(set) var backend:Int64=0
    func begin(_ backend:Int64){self.backend=backend;state = .waiting}
    func closed(_ success:Bool){state = success ? .closed:.failed}
    var confirmed:Bool {state == .notOpened || state == .closed}
}

/// A deadline bounds the caller, not AVFoundation or an uncooperative upstream task.
/// No task group: cancellation of a task group would still join a stuck operation.
@MainActor final class DisplayRetirementJob {
    enum Outcome:Int64 {case completed=1,superseded=2,timedOut=3,failed=4,unavailable=5}
    private static var nextID:Int64=0
    let id:Int64,request:Int64,component:Int64,incarnation:Int64
    let deadline:ContinuousClock.Instant
    private let warningOnly:Bool
    private var deadlineReported=false
    private(set) var result:Outcome?
    private(set) var operationReturned=false
    var onDeadline:(@MainActor ()->Void)?
    var onOperationReturned:(@MainActor (Outcome)->Void)?
    private var waiters:[CheckedContinuation<Outcome,Never>]=[]
    private var timer:Task<Void,Never>?
    init(request:Int64,component:Int64,incarnation:Int64,mode:DisplayRetirementMode,timeout:Duration = .seconds(5),warningOnly:Bool=false) {
        Self.nextID+=1;id=Self.nextID;self.request=request;self.component=component
        self.incarnation=incarnation
        self.warningOnly=warningOnly
        deadline=ContinuousClock.now.advanced(by:timeout)
        let deadline=self.deadline
        timer=Task { @MainActor [weak self] in
            do {try await ContinuousClock().sleep(until:deadline)}catch{return}
            guard let self,!self.operationReturned else{return}
            self.reportDeadline()
        }
    }
    private func reportDeadline() {
        guard !deadlineReported else{return}
        deadlineReported=true
        onDeadline?()
        if !warningOnly && result==nil {resolve(.timedOut)}
    }
    var expired:Bool {(!warningOnly && ContinuousClock.now>=deadline) || result == .timedOut}
    func resolve(_ outcome:Outcome) {
        guard result==nil else{return}
        // An overdue completion cannot win merely because the timer was scheduled late.
        let final:Outcome = outcome == .completed && expired ? .timedOut:outcome
        result=final
        if final != .superseded {timer?.cancel();timer=nil}
        let waiting=waiters;waiters=[];waiting.forEach{$0.resume(returning:final)}
    }
    func run(_ operation:@escaping @MainActor () async ->Outcome) {
        Task { @MainActor [weak self] in
            let outcome=await operation()
            guard let self else{return}
            if ContinuousClock.now>=self.deadline {self.reportDeadline()}
            self.operationReturned=true
            self.timer?.cancel();self.timer=nil;self.onDeadline=nil
            if self.result==nil {self.resolve(outcome)}
            self.onOperationReturned?(outcome);self.onOperationReturned=nil
        }
    }
    func wait()async->Outcome {
        if Task.isCancelled{resolve(.superseded)}
        return await withTaskCancellationHandler {
            if let result{return result}
            return await withCheckedContinuation{waiters.append($0)}
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(.superseded) }
        }
    }
}

#if VISTA_DIAGNOSTICS || VISTA_DISPLAY_RETIREMENT_TEST
/// A diagnostic probe never extends the lifetime it observes.
@MainActor final class DisplayExitWeakWitness<Value:AnyObject> {
    weak var value:Value?
    init(_ value:Value?) {self.value=value}
    var isAlive:Bool {value != nil}
}
#endif

/// Records completed remove-image flushes against the exact object's enqueue serial.
/// Weak entries cannot keep old renderers alive; an immediate flush is not completion.
@MainActor final class DisplayRetirementFlushLedger {
    final class Entry {
        weak var object:AnyObject?
        var enqueues:UInt64=0,removedAt:UInt64?
        init(_ object:AnyObject){self.object=object}
    }
    struct Flush {let entry:Entry,serial:UInt64,remove:Bool}
    private var entries:[ObjectIdentifier:Entry]=[:]
    private func entry(_ object:AnyObject)->Entry {
        let key=ObjectIdentifier(object)
        if let found=entries[key],found.object === object{return found}
        entries=entries.filter{$0.value.object != nil}
        let added=Entry(object);entries[key]=added;return added
    }
    func enqueue(_ object:AnyObject){entry(object).enqueues &+= 1}
    func begin(_ object:AnyObject,remove:Bool)->Flush {
        let e=entry(object);return Flush(entry:e,serial:e.enqueues,remove:remove)
    }
    func end(_ token:Flush) {
        if token.remove,token.entry.enqueues==token.serial {token.entry.removedAt=token.serial}
    }
    func removed(_ object:AnyObject)->Bool {
        let e=entry(object);return e.removedAt==e.enqueues
    }
}
#endif
