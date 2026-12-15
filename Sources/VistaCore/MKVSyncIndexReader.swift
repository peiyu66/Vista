import Foundation

/// Bounded metadata-only Matroska Cue lookup. Structurally valid video Cues
/// are candidate seek points; the playback engine resolves the actual frame.
public enum MKVSyncIndexReader {
    public enum Failure:Error,Equatable {case invalid,unsupported,limitExceeded}
    public static func read(_ file:MediaFile,source:any MediaByteSource,duration:Double) async throws -> PlaybackSyncIndex {
        var reader=Reader(file:file,source:source)
        return try await reader.index(duration:duration)
    }

    private enum ID {
        static let ebml:UInt64=0x1A45DFA3, docType:UInt64=0x4282, segment:UInt64=0x18538067
        static let seekHead:UInt64=0x114D9B74, seek:UInt64=0x4DBB, seekID:UInt64=0x53AB, seekPos:UInt64=0x53AC
        static let info:UInt64=0x1549A966, scale:UInt64=0x2AD7B1
        static let tracks:UInt64=0x1654AE6B, trackEntry:UInt64=0xAE, trackType:UInt64=0x83, trackNumber:UInt64=0xD7
        static let trackScale:UInt64=0x23314F, trackOffset:UInt64=0x537F, codecDelay:UInt64=0x56AA
        static let cues:UInt64=0x1C53BB6B, cuePoint:UInt64=0xBB, cueTime:UInt64=0xB3
        static let cueTrackPositions:UInt64=0xB7, cueTrack:UInt64=0xF7, cueCluster:UInt64=0xF1, cueRelative:UInt64=0xF0
        static let cueCodecState:UInt64=0xEA, cueReference:UInt64=0xDB
        static let cluster:UInt64=0x1F43B675
    }
    private struct Element {
        let id:UInt64, start:UInt64, data:UInt64, end:UInt64, open:Bool
        var length:UInt64 {end-data}
    }
    private struct Window {
        let data:[UInt8], base:UInt64
        var end:UInt64 {base+UInt64(data.count)}
        func fits(_ at:UInt64,_ length:UInt64)->Bool {at>=base && at<=end && length<=end-at}
        func bytes(at:UInt64,count:UInt64)throws -> ArraySlice<UInt8> {
            guard fits(at,count) else{throw Failure.invalid}
            let a=Int(at-base),n=Int(count)
            return data[a..<(a+n)]
        }
        func integer(at:UInt64,count:UInt64)throws -> UInt64 {
            guard count>0,count<=8 else{throw Failure.invalid}
            return try bytes(at:at,count:count).reduce(0){($0<<8)|UInt64($1)}
        }
        func vint(_ at:UInt64,id:Bool=false)throws -> (UInt64,UInt64,Bool) {
            let first=UInt8(try integer(at:at,count:1))
            guard first != 0 else{throw Failure.invalid}
            let n=first.leadingZeroBitCount+1
            guard n<=(id ? 4:8) else{throw Failure.invalid}
            let raw=try integer(at:at,count:UInt64(n))
            if id {return (raw,UInt64(n),false)}
            let mask=(UInt64(1)<<(7*n))-1
            return (raw&mask,UInt64(n),(raw&mask)==mask)
        }
        func element(_ at:UInt64,limit:UInt64)throws -> Element {
            guard at<limit else{throw Failure.invalid}
            let (id,h,_)=try vint(at,id:true)
            guard h<limit-at else{throw Failure.invalid}
            let (size,n,open)=try vint(at+h)
            guard n<=limit-at-h else{throw Failure.invalid}
            let payload=at+h+n
            guard open || size<=limit-payload else{throw Failure.invalid}
            return Element(id:id,start:at,data:payload,end:open ? limit:payload+size,open:open)
        }
        func each(_ element:Element,max:Int=32768,_ visit:(Element)throws ->Void)throws {
            guard !element.open,fits(element.data,element.length) else{throw Failure.invalid}
            var cursor=element.data,count=0
            while cursor<element.end {
                count+=1
                guard count<=max else{throw Failure.limitExceeded}
                if count%256==0 {try Task.checkCancellation()}
                let child=try self.element(cursor,limit:element.end)
                guard !child.open else{throw Failure.unsupported}
                try visit(child)
                cursor=child.end
            }
        }
        func uint(_ element:Element)throws -> UInt64 {try integer(at:element.data,count:element.length)}
    }
    private struct Reader {
        let file:MediaFile,source:any MediaByteSource
        let deadline=ContinuousClock.now + .seconds(8)
        var transferred:UInt64=0
        var requests=0
        mutating func fetch(_ at:UInt64,_ count:UInt64)async throws -> Window {
            try Task.checkCancellation()
            guard count>0,count<=2_097_152,at<=UInt64.max-count else{throw Failure.invalid}
            guard ContinuousClock.now<deadline,requests<24_000,transferred+count<=12_582_912 else{throw Failure.limitExceeded}
            requests+=1;transferred+=count
            let bytes=try await source.read(file,range:at..<(at+count))
            try Task.checkCancellation()
            guard bytes.count==count else{throw Failure.invalid}
            return Window(data:Array(bytes),base:at)
        }
        mutating func prefix(_ at:UInt64,_ end:UInt64,max:UInt64=512)async throws -> Window {
            guard at<end else{throw Failure.invalid}
            return try await fetch(at,min(max,end-at))
        }
        mutating func element(at:UInt64,limit:UInt64,cached:Window?=nil)async throws -> Element {
            guard at<limit else{throw Failure.invalid}
            if let cached,cached.fits(at,min(12,limit-at)) {return try cached.element(at,limit:limit)}
            return try await prefix(at,limit,max:12).element(at,limit:limit)
        }
        mutating func metadata(_ element:Element,max:UInt64)async throws -> Window {
            guard !element.open,element.length<=max else{throw Failure.limitExceeded}
            return try await fetch(element.data,element.length)
        }
        mutating func index(duration:Double)async throws -> PlaybackSyncIndex {
            let size=try await source.fileSize(for:file)
            let first=try await element(at:0,limit:size)
            guard first.id==ID.ebml else{throw Failure.unsupported}
            let ebml=try await metadata(first,max:8192)
            var foundDoc=false
            try ebml.each(first) {child in
                if child.id==ID.docType,child.length==8 {
                    foundDoc=String(decoding:try ebml.bytes(at:child.data,count:8),as:UTF8.self)=="matroska"
                }
            }
            guard foundDoc else{throw Failure.unsupported}
            let segment=try await element(at:first.end,limit:size)
            guard segment.id==ID.segment else{throw Failure.unsupported}
            var known=[UInt64:Element](),seekHeads=[Element]()
            let wants=[ID.info,ID.tracks,ID.cues]
            var cursor=segment.data,firstCluster:UInt64?
            for _ in 0..<48 {
                if cursor>=segment.end || wants.allSatisfy({known[$0] != nil}) {break}
                let e=try await element(at:cursor,limit:segment.end)
                if e.id==ID.cluster { firstCluster=e.start-segment.data;break } // No cluster payload reads.
                guard !e.open else{throw Failure.unsupported}
                if wants.contains(e.id) {
                    guard known[e.id]==nil else{throw Failure.invalid}
                    known[e.id]=e
                }
                if e.id==ID.seekHead {seekHeads.append(e)}
                cursor=e.end
            }
            if !wants.allSatisfy({known[$0] != nil}) {
                for head in seekHeads {
                    let w=try await metadata(head,max:131072)
                    var positions=[UInt64:UInt64]()
                    try w.each(head) {s in
                        guard s.id==ID.seek else{return}
                        var id:UInt64?,pos:UInt64?
                        try w.each(s,max:8) {entry in
                            if entry.id==ID.seekID {id=try w.uint(entry)}
                            if entry.id==ID.seekPos {pos=try w.uint(entry)}
                        }
                        if let id,let pos,wants.contains(id) {
                            guard positions[id]==nil else{throw Failure.invalid}
                            positions[id]=pos
                        }
                    }
                    for id in wants where known[id]==nil {
                        guard let pos=positions[id],pos<segment.length else{continue}
                        let e=try await element(at:segment.data+pos,limit:segment.end)
                        guard e.id==id else{throw Failure.invalid}
                        known[id]=e
                    }
                }
            }
            guard let info=known[ID.info],let tracks=known[ID.tracks],let cues=known[ID.cues] else{throw Failure.unsupported}
            let iw=try await metadata(info,max:262144)
            var scale:UInt64=1_000_000,scaleSeen=false
            try iw.each(info){e in
                if e.id==ID.scale {
                    guard !scaleSeen else{throw Failure.invalid}
                    scaleSeen=true;scale=try iw.uint(e)
                }
            }
            guard (1...1_000_000_000).contains(scale) else{throw Failure.unsupported}
            let tw=try await metadata(tracks,max:524288)
            var video:UInt64?
            try tw.each(tracks,max:2048) {e in
                guard e.id==ID.trackEntry else{return}
                var number:UInt64?,type:UInt64?,standard=true
                try tw.each(e,max:256) {f in
                    switch f.id {
                    case ID.trackNumber:number=try tw.uint(f)
                    case ID.trackType:type=try tw.uint(f)
                    case ID.trackScale:
                        let val=try tw.uint(f)
                        standard = standard && ((f.length==4 && val==0x3f800000) || (f.length==8 && val==0x3ff0000000000000))
                    case ID.codecDelay,ID.trackOffset: if try tw.uint(f) != 0 {standard=false}
                    default:break
                    }
                }
                if type==1 {
                    guard video==nil,let number,number>0,standard else{throw Failure.unsupported}
                    video=number
                }
            }
            guard let video else{throw Failure.unsupported}
            let cw=try await metadata(cues,max:2_097_152)
            var points=[PlaybackSyncTime](),seen=Set<UInt64>()
            try cw.each(cues) {point in
                guard point.id==ID.cuePoint else{return}
                var time:UInt64?,locations=[Element]()
                try cw.each(point,max:128){e in
                    if e.id==ID.cueTime {
                        guard time==nil else{throw Failure.invalid};time=try cw.uint(e)
                    }
                    if e.id==ID.cueTrackPositions {locations.append(e)}
                }
                guard let time else{throw Failure.invalid}
                var sawVideo=false
                for location in locations {
                    var track:UInt64?,cluster:UInt64?,relative:UInt64?,safe=true
                    try cw.each(location,max:128) {e in
                        switch e.id {
                        case ID.cueTrack:guard track==nil else{throw Failure.invalid};track=try cw.uint(e)
                        case ID.cueCluster:guard cluster==nil else{throw Failure.invalid};cluster=try cw.uint(e)
                        case ID.cueRelative:guard relative==nil else{throw Failure.invalid};relative=try cw.uint(e)
                        case ID.cueCodecState:if try cw.uint(e) != 0 {safe=false}
                        case ID.cueReference:safe=false
                        default:break
                        }
                    }
                    if track==video {
                        guard safe,!sawVideo,let cluster,cluster < segment.length,
                              firstCluster.map({cluster >= $0}) ?? true,
                              relative.map({$0 < segment.length-cluster}) ?? true,
                              !(cues.start..<cues.end).contains(segment.data+cluster),
                              seen.insert(time).inserted else{throw Failure.unsupported}
                        guard seen.count<=8192 else{throw Failure.limitExceeded}
                        let (nanos,overflow)=time.multipliedReportingOverflow(by:scale)
                        guard !overflow,let value=Int64(exactly:nanos),
                              let point=PlaybackSyncTime(value:value,scale:1_000_000_000) else{throw Failure.unsupported}
                        if point.seconds<duration {points.append(point)}
                        sawVideo=true
                    }
                }
            }
            guard points.count>=2,let result=PlaybackSyncIndex(exactTimes:points,duration:duration) else{throw Failure.unsupported}
            return result
        }
    }
}
