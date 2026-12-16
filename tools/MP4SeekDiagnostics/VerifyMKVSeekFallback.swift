// Standalone synthetic check compiled together with SerializedSeekPolicy.swift.
@main enum VerifyMKVSeekFallback {
    static func main() {
        let policy=SeekPolicy(durationUS:20_000_000)
        var gate=SerializedSeekGate(policy:policy)
        let first=gate.request(4_000_000)!.request
        precondition(gate.begin()==first)
        precondition(gate.retargetRejectedManual(nonce:first.nonce,targetUS:4_250_000))
        precondition(gate.active?.targetUS==4_250_000)
        precondition(!gate.retargetRejectedManual(nonce:first.nonce,targetUS:4_500_000))
        precondition(gate.finish(nonce:first.nonce,observed:true))

        let old=gate.request(6_000_000)!.request
        precondition(gate.begin()==old)
        let newer=gate.request(7_000_000)!.request
        precondition(!gate.retargetRejectedManual(nonce:old.nonce,targetUS:6_250_000))
        precondition(gate.supersedeUndispatched(nonce:old.nonce))
        precondition(gate.begin()==newer)
        precondition(gate.finish(nonce:newer.nonce,observed:false))
        precondition(!gate.retargetRejectedManual(nonce:newer.nonce,targetUS:7_250_000))
        precondition(gate.blocked)
        print("PASS: one retry only; supersession and timeout prevent retry")
    }
}
