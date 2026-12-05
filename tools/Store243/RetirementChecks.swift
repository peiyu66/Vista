import Foundation

@main struct RetirementChecks {
    @MainActor static func main() async {
        func job(_ timeout:Duration = .seconds(2))->DisplayRetirementJob {
            DisplayRetirementJob(request:0,component:1,incarnation:0,mode:.all,timeout:timeout)
        }
        precondition(DisplayRetirementMode.selected.cleansRenderer)
        precondition(DisplayRetirementMode.selected.releasesUpstream)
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
        print("Display retirement: renderer identity, clear vs preserve, upstream witness, terminal result, timeout passed.")
    }
}
