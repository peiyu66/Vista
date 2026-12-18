import Foundation

@MainActor final class Gate {
    private var opened=false
    private var continuation:CheckedContinuation<Void,Never>?
    func wait() async {
        guard !opened else{return}
        await withCheckedContinuation {continuation=$0}
    }
    func open() {opened=true;continuation?.resume();continuation=nil}
}

@main struct RetirementChecks {
    @MainActor static func main() async {
        func job(_ timeout:Duration = .seconds(2))->DisplayRetirementJob {
            DisplayRetirementJob(request:0,component:1,incarnation:0,mode:.all,timeout:timeout)
        }
        precondition(DisplayRetirementMode.selected.cleansRenderer)
        precondition(DisplayRetirementMode.selected.releasesUpstream)
        var disposable:NSObject?=NSObject()
        let weakWitness=DisplayExitWeakWitness(disposable)
        precondition(weakWitness.isAlive)
        disposable=nil
        precondition(!weakWitness.isAlive && weakWitness.value==nil)
        let absent=DisplayExitWeakWitness<NSObject>(nil)
        precondition(!absent.isAlive)
        let ledger=DisplayRetirementFlushLedger()
        let first=NSObject(), second=NSObject()
        ledger.enqueue(first)
        let cleared=ledger.begin(first,remove:true)
        ledger.end(cleared)
        precondition(ledger.removed(first) && !ledger.removed(second))
        ledger.enqueue(first)
        precondition(!ledger.removed(first))
        let stale=ledger.begin(first,remove:true)
        ledger.enqueue(first); ledger.end(stale)
        precondition(!ledger.removed(first))
        let preserved=ledger.begin(first,remove:false)
        ledger.end(preserved)
        precondition(!ledger.removed(first))
        let witness=DisplayRetirementWitness()
        precondition(witness.confirmed)
        witness.begin(1); precondition(!witness.confirmed)
        witness.closed(true); precondition(witness.confirmed)
        witness.closed(false); precondition(!witness.confirmed)
        let finished=job()
        finished.run { .completed }
        let result=await finished.wait()
        precondition(result == .completed)
        let timed=job(.milliseconds(15))
        timed.run { try? await Task.sleep(for:.milliseconds(55)); return .completed }
        let timeout=await timed.wait()
        precondition(timeout == .timedOut)
        try? await Task.sleep(for:.milliseconds(75))
        precondition(timed.result == .timedOut)
        let allowExitFlush=Gate(),exitOverdue=Gate()
        var exitWarnings=0
        var exitResult:DisplayRetirementJob.Outcome?
        let exit=DisplayRetirementJob(request:0,component:1,incarnation:0,mode:.all,
            timeout:.milliseconds(15),warningOnly:true)
        exit.onDeadline={exitWarnings+=1;exitOverdue.open()}
        exit.onOperationReturned={exitResult=$0}
        exit.run { await allowExitFlush.wait();return .completed }
        await exitOverdue.wait()
        precondition(exitWarnings==1 && exit.result==nil && !exit.expired && !exit.operationReturned)
        allowExitFlush.open()
        let exitWait=await exit.wait()
        precondition(exitWait == .completed && exitResult == .completed && exitWarnings==1)

        let allowNavigationFlush=Gate(),navigationActuallyReturned=Gate()
        var navigationOperationResult:DisplayRetirementJob.Outcome?
        let navigation=job(.milliseconds(15))
        navigation.onOperationReturned={navigationOperationResult=$0;navigationActuallyReturned.open()}
        navigation.run { await allowNavigationFlush.wait();return .completed }
        let navigationWait=await navigation.wait()
        precondition(navigationWait == .timedOut && !navigation.operationReturned)
        allowNavigationFlush.open()
        await navigationActuallyReturned.wait()
        precondition(navigation.result == .timedOut && navigationOperationResult == .completed)
        print("Display retirement: renderer identity, clear vs preserve, upstream witness, terminal result, timeout, and late cleanup passed.")
    }
}
