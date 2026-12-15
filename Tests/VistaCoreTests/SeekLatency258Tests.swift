import Foundation
import Testing
@testable import VistaCore

#if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
private final class SummarySink:@unchecked Sendable {
    let lock=NSLock()
    private var items=[[LifecycleField:Double]]()
    func put(_ fields:[LifecycleField:Double]) {lock.lock();defer{lock.unlock()};items.append(fields)}
    func read()->[[LifecycleField:Double]] {lock.lock();defer{lock.unlock()};return items}
}
struct SeekLatency258Tests {
    private func sample(_ sink:SummarySink,snap:Bool,index:Int)->SeekLatency258 {
        SeekLatency258(start:10,raw:20.4,target:20,indexState:index,snap:snap,source:1,container:1,paused:false,emit:sink.put)
    }

    @Test func fastFrameAndMissingFlatRendererDoNotCreateFalseStallOrDoubleReport() {
        let sink=SummarySink(),trace=sample(sink,snap:true,index:3)
        trace.mark(.issued,at:10.01)
        trace.mark(.nativeCallback,at:10.15,value:1)
        trace.mark(.firstFrame,at:10.18,value:20)
        trace.mark(.targetFrame,at:10.18,value:20)
        trace.finish(.deadline,at:18)
        trace.finish(.observed,at:19)
        #expect(sink.read().isEmpty)
    }

    @Test func slowTraceKeepsFallbackAndActualPtsAndOnlyCountsSupplyBeforeTarget()throws {
        let sink=SummarySink(),trace=sample(sink,snap:false,index:1)
        trace.mark(.issued,at:10.01)
        trace.mark(.firstDemand,at:10.11)
        trace.response(bytes:100,at:10.12)
        trace.response(bytes:200,at:10.18)
        trace.mark(.nativeCallback,at:10.20,value:1)
        trace.mark(.firstFrame,at:10.21,value:12)
        trace.mark(.targetFrame,at:10.75,value:20.10)
        trace.response(bytes:900,at:10.76)
        trace.mark(.renderer,at:10.78)
        #expect(trace.hasFrameAndRenderer())
        trace.finish(.observed,at:10.79)
        trace.finish(.deadline,at:18)
        let row=try #require(sink.read().first)
        #expect(sink.read().count==1)
        #expect(row[.seekIndexState]==1 && row[.seekSnapped]==0)
        #expect(row[.seekRawTarget]==20.4 && row[.seekTarget]==20)
        #expect(row[.seekFirstPTS]==12 && row[.framePTS]==20.1)
        #expect(row[.seekDeliveredBytes]==300)
        #expect(abs((row[.seekLastResponseMS] ?? 0)-180)<0.001)
        #expect(abs((row[.durationMS] ?? 0)-780)<0.001)
    }

    @Test func measuresNonOverlappingSupplyAndPendingDemandAcrossCallback()throws {
        let sink=SummarySink(),trace=sample(sink,snap:true,index:3)
        trace.mark(.issued,at:10.01)
        trace.mark(.firstDemand,at:10.1)
        trace.demand(1,active:true,at:10.1)
        trace.beginRead(at:10.2)
        trace.beginRead(at:10.3)
        trace.mark(.nativeCallback,at:10.4,value:1)
        trace.endRead(started:10.2,at:10.5)
        trace.response(bytes:1024,at:10.51)
        trace.endRead(started:10.3,at:10.6)
        trace.demand(1,active:false,at:10.7)
        trace.mark(.targetFrame,at:11,value:20)
        trace.finish(.observed,at:11)
        let r=try #require(sink.read().first)
        for (field,ms) in [(LifecycleField.seekReadSpanBeforeCallbackMS,200.0),(.seekReadSpanAfterCallbackMS,200.0),(.seekNoDemandAfterCallbackMS,300.0)] {
            #expect(abs((r[field] ?? -1)-ms)<0.001)
        }
        #expect(r[.seekAfterCallbackBytes]==1024)
    }
    @Test func timeoutDoesNotInventAFrameOrAVPlayerCallbackForMKV()throws {
        let sink=SummarySink(),trace=sample(sink,snap:true,index:3)
        trace.mark(.issued,at:10.01)
        trace.mark(.engineReturn,at:10.19)
        trace.finish(.deadline,at:18)
        let row=try #require(sink.read().first)
        #expect(row[.seekEngineMS] != nil)
        #expect(row[.seekCallbackMS]==nil && row[.framePTS]==nil)
        #expect(row[.outcome]==5)
    }

    @Test func lateIndexDoesNotChangeTheRouteOfTheGesture()throws {
        let owner=UUID()
        let ready=try #require(PlaybackSyncIndex(times:[10,20,30],duration:40))
        var drag=PlaybackScrubInteraction()
        drag.begin(owner:owner,position:10,indexState:1)
        drag.update(18,owner:owner,initialPosition:10,syncIndex:ready,indexState:3)
        let selection=drag.finishSelection(owner:owner)
        let value=try #require(selection)
        #expect(!value.isFast && value.indexState==1 && value.rawPosition==18 && value.position==18)
    }
}
#endif


@Test func exactNativeSeekFrameRetainsOldPresentationUntilTarget() {
    #expect(!PlaybackSeekFrameGate.accepts(902.768,exactTarget:1106.238))
    #expect(!PlaybackSeekFrameGate.accepts(1106.238+0.5,exactTarget:1106.238))
    #expect(!PlaybackSeekFrameGate.accepts(.nan,exactTarget:1106.238))
    #expect(PlaybackSeekFrameGate.accepts(1106.305,exactTarget:1106.238))
    #expect(PlaybackSeekFrameGate.accepts(902.768,exactTarget:nil))
}
