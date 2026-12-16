import Foundation

/// A native playback timestamp. Keep the rational until submitting the seek.
public struct PlaybackSyncTime: Sendable, Equatable {
    public let value:Int64
    public let timescale:Int32
    public var seconds:Double {Double(value)/Double(timescale)}
    /// A coarser seek clock must never land before a known indexed point.
    public var microsecondsAtOrAfter:Int64? {
        let scale=Int64(timescale), remainder=(value % scale)*1_000_000
        let (base,overflow)=(value / scale).multipliedReportingOverflow(by:1_000_000)
        let (result,additionOverflow)=base.addingReportingOverflow((remainder+scale-1)/scale)
        return overflow || additionOverflow ? nil:result
    }
    init?(value:Int64,scale:Int64) {
        guard value>=0,scale>0 else{return nil}
        let divisor=Self.gcd(value,scale), denominator=scale/divisor
        guard let timescale=Int32(exactly:denominator) else{return nil}
        self.value=value/divisor;self.timescale=timescale
    }
    static func gcd(_ a:Int64,_ b:Int64)->Int64 {
        var x=a,y=b
        while y != 0 {(x,y)=(y,x%y)}
        return x
    }
}

/// Normalized presentation timestamps of independently decodable video samples.
public struct PlaybackSyncIndex: Sendable {
    private let times:[Double]
    private let exactTimes:[Double:PlaybackSyncTime]
    public init?(times:[Double],duration:Double) {
        guard duration.isFinite,duration>0 else{return nil}
        exactTimes=[:]
        self.times=Array(Set(times.filter{$0.isFinite && $0>=0 && $0<duration})).sorted()
        guard !self.times.isEmpty else{return nil}
    }
    init?(exactTimes points:[PlaybackSyncTime],duration:Double) {
        guard duration.isFinite,duration>0 else{return nil}
        var index=[Double:PlaybackSyncTime]()
        index.reserveCapacity(points.count)
        for point in points where point.seconds<duration {
            if let other=index.updateValue(point,forKey:point.seconds),other != point {return nil}
        }
        guard !index.isEmpty else{return nil}
        exactTimes=index;times=index.keys.sorted()
    }
    /// Only an already-matched index point can produce a native timestamp.
    public func exactTime(at position:Double)->PlaybackSyncTime? {exactTimes[position]}
    public func nearest(_ seconds:Double)->Double? {
        guard seconds.isFinite else{return nil}
        var l=0,r=times.count
        while l<r {
            let m=l+(r-l)/2
            if times[m]<seconds {l=m+1} else {r=m}
        }
        if l==0 {return times[0]}
        if l==times.count {return times[l-1]}
        return seconds-times[l-1] <= times[l]-seconds ? times[l-1]:times[l]
    }
}

/// One slider edit, owned by one playback generation. Playback itself keeps running
/// until a changed edit is committed; this value never pauses or resumes a player.
public struct PlaybackScrubInteraction: Sendable {
    public private(set) var owner: UUID?
    public private(set) var position: Double = 0
    public private(set) var changed = false
    private var syncIndex:PlaybackSyncIndex?
    private var rawPosition=0.0
    #if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
    private var startIndexState=0
    #endif
    public var isActive: Bool { owner != nil }
    public var isFast:Bool {syncIndex != nil}
    public struct Selection: Sendable {
        public let position:Double
        public let isFast:Bool
        public let rawPosition:Double
        #if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
        public let releaseUptime:Double
        public let indexState:Int
        #endif
    }
    public init() {}

    /// SwiftUI may deliver a binding setter before editingBegan. A later begin for
    /// the same owner must preserve that setter's target and change evidence.
    public mutating func begin(owner: UUID, position: Double, syncIndex:PlaybackSyncIndex?=nil,indexState:Int=0) {
        guard position.isFinite else { return }
        guard self.owner != owner else { return }
        self.owner = owner; self.position = position; changed = false;self.syncIndex=syncIndex
        rawPosition=position
        #if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
        startIndexState=indexState
        #endif
    }

    public mutating func update(_ value: Double, owner: UUID, initialPosition: Double, syncIndex:PlaybackSyncIndex?=nil,indexState:Int=0) {
        guard value.isFinite, initialPosition.isFinite else { return }
        begin(owner: owner, position: initialPosition,syncIndex:syncIndex,indexState:indexState)
        rawPosition=value
        if !changed && value==position {return}
        let target=self.syncIndex?.nearest(value) ?? value
        if target != position { changed = true }
        position = target
    }

    /// Exact equality only. A real edit that returns to its starting value still
    /// commits. A stale end cannot consume a newer owner's interaction.
    public mutating func finish(owner: UUID) -> Double? {
        finishSelection(owner:owner)?.position
    }

    public mutating func finishSelection(owner:UUID)->Selection? {
        guard self.owner==owner else{return nil}
        #if VISTA_DIAGNOSTICS && VISTA_SEEK_LATENCY258
        let selected=changed ? Selection(position:position,isFast:isFast,rawPosition:rawPosition,
            releaseUptime:ProcessInfo.processInfo.systemUptime,indexState:startIndexState) : nil
        #else
        let selected=changed ? Selection(position:position,isFast:isFast,rawPosition:rawPosition) : nil
        #endif
        cancel()
        return selected
    }

    /// The ordinary slider uses this exact synchronous submission seam. It does
    /// not inspect preparation or pause state: changed edits retain the existing
    /// Controller seek/supersession semantics, including a second pending seek.
    @discardableResult
    public mutating func finish(owner: UUID, submit: (Double) -> Void) -> Bool {
        guard let target = finish(owner: owner) else { return false }
        submit(target)
        return true
    }

    public mutating func cancel() { self = Self() }

    public mutating func retainOnly(owner: UUID?) {
        if self.owner != owner { cancel() }
    }
}

/// Exact indexed native-video scrubs must not publish an old-position pixel.
public enum PlaybackSeekFrameGate {
    public static func accepts(_ pts:Double,exactTarget:Double?)->Bool {
        guard let exactTarget else{return true}
        return pts.isFinite && abs(pts-exactTarget)<=0.25
    }
}
