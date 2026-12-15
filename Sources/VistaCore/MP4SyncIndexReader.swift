import Foundation

/// MP4 metadata only: seek past media payloads and map video sync sample numbers
/// to the presentation timeline. Never sends reads to AVAsset/AVPlayer.
public enum MP4SyncIndexReader {
    public enum Failure:Error,Equatable {case invalid,unsupported,limitExceeded}
    private static let movieLimit=12*1_048_576
    private static let chunk=1_048_576

    public static func read(_ file:MediaFile,source:any MediaByteSource,duration:Double) async throws -> PlaybackSyncIndex {
        let size=try await source.fileSize(for:file)
        var offset:UInt64=0,boxes=0
        var sawFileType=false,sawMediaPayload=false,movieRange:Range<UInt64>?
        while offset<size {
            try Task.checkCancellation()
            boxes+=1
            guard boxes<=128 else{throw Failure.limitExceeded}
            guard size-offset>=8 else{throw Failure.invalid}
            let header=try await exact(source,file,offset..<(offset+8))
            var length=word(Array(header),0,4),headerSize:UInt64=8
            let type=String(decoding:header.suffix(4),as:UTF8.self)
            if length==1 {
                guard size-offset>=16 else{throw Failure.invalid}
                length=word(Array(try await exact(source,file,(offset+8)..<(offset+16))),0,8)
                headerSize=16
            } else if length==0 {length=size-offset}
            guard length>=headerSize,length<=size-offset else{throw Failure.invalid}
            switch type {
            case "ftyp":sawFileType=true
            case "mdat":sawMediaPayload=true
            case "moof":throw Failure.unsupported
            case "moov":
                guard movieRange==nil else{throw Failure.invalid}
                guard length-headerSize<=movieLimit else{throw Failure.limitExceeded}
                movieRange=(offset+headerSize)..<(offset+length)
            default:break
            }
            offset+=length
        }
        let legacyMOV=file.components.last.map{($0 as NSString).pathExtension.lowercased()=="mov"}==true
        guard sawFileType || (legacyMOV && sawMediaPayload),let movieRange else{throw Failure.unsupported}
        var movie=[UInt8](),position=movieRange.lowerBound
        movie.reserveCapacity(Int(movieRange.count))
        while position<movieRange.upperBound {
            let end=position+min(UInt64(chunk),movieRange.upperBound-position)
            movie.append(contentsOf:try await exact(source,file,position..<end))
            position=end
        }
        try Task.checkCancellation()
        var parser=Parser(bytes:movie)
        return try parser.parse(duration:duration)
    }

    private static func exact(_ source:any MediaByteSource,_ file:MediaFile,_ range:Range<UInt64>) async throws -> Data {
        try Task.checkCancellation()
        let result=try await source.read(file,range:range)
        try Task.checkCancellation()
        guard result.count==range.count else{throw Failure.invalid}
        return result
    }

    private static func word(_ bytes:[UInt8],_ offset:Int,_ length:Int)->UInt64 {
        bytes[offset..<(offset+length)].reduce(0){($0<<8)|UInt64($1)}
    }

    private struct Box {let type:String;let payload:Range<Int>}
    private struct Parser {
        let bytes:[UInt8]
        var boxCount=0
        func u(_ offset:Int,_ n:Int=4)->UInt64 {MP4SyncIndexReader.word(bytes,offset,n)}
        mutating func children(_ r:Range<Int>) throws -> [Box] {
            var a=r.lowerBound,result=[Box]()
            while a<r.upperBound {
                boxCount+=1
                guard boxCount<=4096 else{throw Failure.limitExceeded}
                guard r.upperBound-a>=8 else{throw Failure.invalid}
                let type=String(decoding:bytes[(a+4)..<(a+8)],as:UTF8.self)
                var length=u(a),h=8
                if length==1 {
                    guard r.upperBound-a>=16 else{throw Failure.invalid}
                    length=u(a+8,8);h=16
                } else if length==0 {length=UInt64(r.upperBound-a)}
                guard length>=h,length<=r.upperBound-a else{throw Failure.invalid}
                result.append(.init(type:type,payload:(a+h)..<(a+Int(length))))
                a+=Int(length)
            }
            return result
        }
        func one(_ name:String,_ list:[Box],optional:Bool=false) throws -> Box? {
            let boxes=list.filter{$0.type==name}
            guard boxes.count<2 else{throw Failure.invalid}
            guard optional || !boxes.isEmpty else{throw Failure.unsupported}
            return boxes.first
        }
        func version(_ r:Range<Int>,max:UInt8=0) throws -> UInt8 {
            guard r.count>=4 else{throw Failure.invalid}
            let v=bytes[r.lowerBound]
            guard v<=max,u(r.lowerBound+1,3)==0 else{throw Failure.unsupported}
            return v
        }
        func timeScale(_ box:Box) throws -> Int64 {
            let r=box.payload, v=try version(r,max:1),offset=v==0 ? 12:20
            guard r.count>=offset+4 else{throw Failure.invalid}
            let scale=u(r.lowerBound+offset)
            guard scale>0 else{throw Failure.invalid}
            return Int64(scale)
        }
        func table(_ box:Box,stride:Int,maxVersion:UInt8=0) throws -> (UInt8,Range<Int>) {
            let r=box.payload,v=try version(r,max:maxVersion)
            guard r.count>=8 else{throw Failure.invalid}
            let n=Int(u(r.lowerBound+4))
            guard n<=(r.count-8)/stride,r.count-8==n*stride else{throw Failure.invalid}
            return (v,(r.lowerBound+8)..<r.upperBound)
        }

        private struct EditMap {
            let start:Int64,length:Int64?,lead:Int64
            let movieScale:Int64,mediaScale:Int64
            func presentation(_ pts:Int64)throws->PlaybackSyncTime? {
                guard pts>=start else{return nil}
                let offset=pts-start
                if let length {
                    // Compare rational durations using full-width integer products.
                    let a=UInt64(offset).multipliedFullWidth(by:UInt64(movieScale))
                    let b=UInt64(length).multipliedFullWidth(by:UInt64(mediaScale))
                    guard a.high<b.high || (a.high==b.high && a.low<b.low) else{return nil}
                }
                if lead==0 {
                    guard let time=PlaybackSyncTime(value:offset,scale:mediaScale) else{throw Failure.unsupported}
                    return time
                }
                // Reduce each fraction before establishing a common timebase. Never
                // truncate to 60 kHz; source clocks and edit scales need not divide it.
                let x=PlaybackSyncTime.gcd(offset,mediaScale),y=PlaybackSyncTime.gcd(lead,movieScale)
                let m=mediaScale/x,n=movieScale/y,d=PlaybackSyncTime.gcd(m,n)
                let (scale,scaleOverflow)=m.multipliedReportingOverflow(by:n/d)
                let (a,aOverflow)=(offset/x).multipliedReportingOverflow(by:n/d)
                let (b,bOverflow)=(lead/y).multipliedReportingOverflow(by:m/d)
                let (sum,sumOverflow)=a.addingReportingOverflow(b)
                guard !scaleOverflow,!aOverflow,!bOverflow,!sumOverflow,
                      let time=PlaybackSyncTime(value:sum,scale:scale) else{throw Failure.unsupported}
                return time
            }
        }
        /// Standard leading empty edit(s) then one forward, unit-rate media segment.
        /// Complex/repeated/dwell timelines stay in ordinary positioning.
        private func edit(_ box:Box?,movieScale:Int64,mediaScale:Int64) throws -> EditMap {
            guard let box else{return .init(start:0,length:nil,lead:0,movieScale:movieScale,mediaScale:mediaScale)}
            let v=try version(box.payload,max:1),w=v==0 ? 4:8
            let stride=w*2+4,(_,entries)=try table(box,stride:stride,maxVersion:1)
            var lead:Int64=0,result:EditMap?
            guard (1...32).contains(entries.count/stride) else{throw Failure.unsupported}
            for p in Swift.stride(from:entries.lowerBound,to:entries.upperBound,by:stride) {
                let encoded=u(p+w,w)
                let time=v==0 ? Int64(Int32(bitPattern:UInt32(encoded))):Int64(bitPattern:encoded)
                guard result==nil,let length=Int64(exactly:u(p,w)),length>0,
                      u(p+w*2)==0x0001_0000,time>=(-1) else{throw Failure.unsupported}
                if time == -1 {
                    let (total,overflow)=lead.addingReportingOverflow(length)
                    guard !overflow else{throw Failure.unsupported}
                    lead=total
                } else {result = .init(start:time,length:length,lead:lead,movieScale:movieScale,mediaScale:mediaScale)}
            }
            guard let result else{throw Failure.unsupported}
            return result
        }

        mutating func parse(duration:Double) throws -> PlaybackSyncIndex {
            let root=try children(0..<bytes.count)
            guard !root.contains(where:{$0.type=="mvex"}),
                  let movieHeader=try one("mvhd",root) else{throw Failure.unsupported}
            var video:([Box],[Box])?
            for track in root where track.type=="trak" {
                let tr=try children(track.payload)
                guard let mdia=try one("mdia",tr) else{throw Failure.invalid}
                let md=try children(mdia.payload)
                guard let h=try one("hdlr",md),h.payload.count>=12 else{throw Failure.invalid}
                _=try version(h.payload)
                if String(decoding:bytes[(h.payload.lowerBound+8)..<(h.payload.lowerBound+12)],as:UTF8.self)=="vide" {
                    guard video==nil else{throw Failure.unsupported}
                    video=(tr,md)
                }
            }
            guard let (track,media)=video,let mdhd=try one("mdhd",media),
                  let minf=try one("minf",media) else{throw Failure.unsupported}
            let mediaScale=try timeScale(mdhd)
            let info=try children(minf.payload)
            guard let stbl=try one("stbl",info) else{throw Failure.invalid}
            let sampleTable=try children(stbl.payload)
            // Without an explicit sparse sync table (e.g. an all-intra file) there
            // is nothing to gain from snapping. Keep the existing precise slider.
            guard let sync=try one("stss",sampleTable),let decode=try one("stts",sampleTable) else{throw Failure.unsupported}
            let timing=try table(decode,stride:8).1
            let comp=try one("ctts",sampleTable,optional:true).map{try table($0,stride:8,maxVersion:1)}
            let syncEntries=try table(sync,stride:4).1
            guard (1...500_000).contains(syncEntries.count/4) else{throw Failure.limitExceeded}
            let edits=try one("edts",track,optional:true)
            let editBox:Box?
            if let edits {let boxes=try children(edits.payload);editBox=try one("elst",boxes)}
            else {editBox=nil}
            let mapping=try edit(editBox,movieScale:timeScale(movieHeader),mediaScale:mediaScale)

            var decodeRun=RunCursor(bytes:bytes,entries:timing,signed:false)
            var offsetRun=comp.map{RunCursor(bytes:bytes,entries:$0.1,signed:$0.0==1)}
            var times=[PlaybackSyncTime](),previous:UInt64=0,entry=0
            times.reserveCapacity(syncEntries.count/4)
            for i in stride(from:syncEntries.lowerBound,to:syncEntries.upperBound,by:4) {
                if entry%1024==0 {try Task.checkCancellation()}
                entry+=1
                let sample=u(i)
                guard sample>previous else{throw Failure.invalid}
                previous=sample
                let k=Int64(sample-1)
                let dts=try decodeRun.value(at:k,timestamp:true)
                let delta=try offsetRun?.value(at:k,timestamp:false) ?? 0
                let (pts,overflow)=dts.addingReportingOverflow(delta)
                guard !overflow else{throw Failure.invalid}
                if let time=try mapping.presentation(pts) {times.append(time)}
            }
            let samples=try decodeRun.finish()
            if var offsetRun,try offsetRun.finish() != samples {throw Failure.invalid}
            guard let index=PlaybackSyncIndex(exactTimes:times,duration:duration) else{throw Failure.unsupported}
            return index
        }
    }

    /// Walk only the run-length table, not every sample/decoded frame. Sync
    /// entries are ordered, so each timing row is visited at most once.
    private struct RunCursor {
        let bytes:[UInt8],entries:Range<Int>,signed:Bool
        var position:Int
        var start:Int64=0,end:Int64=0,base:Int64=0,value:Int64=0
        init(bytes:[UInt8],entries:Range<Int>,signed:Bool) {
            self.bytes=bytes;self.entries=entries;self.signed=signed;position=entries.lowerBound
        }
        mutating func next() throws {
            guard position<entries.upperBound else{throw Failure.invalid}
            if (position-entries.lowerBound)/8%1024==0 {try Task.checkCancellation()}
            let count=Int64(MP4SyncIndexReader.word(bytes,position,4))
            let raw=MP4SyncIndexReader.word(bytes,position+4,4)
            guard count>0,count<=20_000_000-end else{throw Failure.limitExceeded}
            base+=(end-start)*value
            start=end;end+=count
            value=signed ? Int64(Int32(bitPattern:UInt32(raw))):Int64(raw)
            position+=8
        }
        mutating func value(at sample:Int64,timestamp:Bool) throws -> Int64 {
            while sample>=end {try next()}
            return timestamp ? base+(sample-start)*value:value
        }
        mutating func finish() throws -> Int64 {
            while position<entries.upperBound {try next()}
            return end
        }
    }
}
