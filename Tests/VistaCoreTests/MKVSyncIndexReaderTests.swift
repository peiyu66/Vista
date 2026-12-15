import Foundation
import Testing
@testable import VistaCore

private actor MatroskaFixtureSource:MediaByteSource {
    let data:Data
    private(set) var bytesRead=0
    private(set) var requests=[Range<UInt64>]()
    init(_ data:Data){self.data=data}
    func fileSize(for file:MediaFile) async throws -> UInt64 {UInt64(data.count)}
    func read(_ file:MediaFile,range:Range<UInt64>) async throws -> Data {
        bytesRead+=range.count;requests.append(range)
        return data.subdata(in:Int(range.lowerBound)..<Int(range.upperBound))
    }
}
private func integer(_ n:Int,_ count:Int)->Data {
    Data((0..<count).reversed().map {UInt8(truncatingIfNeeded:n>>($0*8))})
}
private func element(_ id:Int,_ payload:Data)->Data {
    let length=(1...4).first{ id < (1<<($0*8)) }!
    let size=(1...4).first {payload.count < (1<<($0*7))-1}!
    return integer(id,length)+integer((1<<(size*7))|payload.count,size)+payload
}
private func number(_ id:Int,_ n:Int,_ bytes:Int=1)->Data {element(id,integer(n,bytes))}
private func matroskaFixture(firstKey:Bool=true, includeCues:Bool=true, secondVideo:Bool=false,
                              includeRelative:Bool=true, incorrectTime:Bool=false, group:Bool=false,
                              referenced:Bool=false,invalidOffset:Bool=false,scale:Int=1_000_000)->Data {
    let ebml=element(0x1a45dfa3,element(0x4282,Data("matroska".utf8)))
    let info=element(0x1549a966,number(0x2ad7b1,scale,3))
    let track=element(0xae,number(0xd7,1)+number(0x83,1))
    let audioTrack=element(0xae,number(0xd7,2)+number(0x83,secondVideo ? 1:2))
    let tracks=element(0x1654ae6b,track+audioTrack)
    func cluster(_ t:Int,_ key:Bool)->(Data,Int) {
        let timestamp=number(0xe7,t,2)
        let audio=element(0xa3,Data([0x82,0,0,0x80])+Data(repeating:1,count:3500))
        let video=group
            ? element(0xa0,element(0xa1,Data([0x81,0,0,0])+Data(repeating:2,count:80_000))+(referenced ? number(0xfb,1):Data()))
            : element(0xa3,Data([0x81,0,0,key ? 0x80:0])+Data(repeating:2,count:80_000))
        return (element(0x1f43b675,timestamp+audio+video),timestamp.count+audio.count)
    }
    let (a,ar)=cluster(0,firstKey),(b,br)=cluster(3000,true)
    func seekHead(_ at:Int)->Data {
        element(0x114d9b74,element(0x4dbb,number(0x53ab,0x1c53bb6b,4)+number(0x53ac,at,4)))
    }
    let base=seekHead(0).count+info.count+tracks.count
    func point(_ time:Int,_ position:Int,_ relative:Int,_ track:Int=1)->Data {
        let hint=includeRelative ? number(0xf0,relative,4):Data()
        let fields=number(0xf7,track)+number(0xf1,position,4)+hint
        return element(0xbb,number(0xb3,time,2)+element(0xb7,fields))
    }
    let firstPoints=point(0,base,ar)+point(3000,base,0,2)
    let index=element(0x1c53bb6b,firstPoints+point(incorrectTime ? 3001:3000,invalidOffset ? Int(UInt32.max):base+a.count,br))
    let segment=element(0x18538067,seekHead(base+a.count+b.count)+info+tracks+a+b+(includeCues ? index:Data()))
    return ebml+segment
}

struct MKVSyncIndexReaderTests {
    @Test(arguments:[true,false]) func usesVideoCuesWithoutReadingClusterPayload(relative:Bool)async throws {
        let data=matroskaFixture(includeRelative:relative)
        let source=MatroskaFixtureSource(data),file=try MediaFile(components:["cues.mkv"])
        let index=try await MKVSyncIndexReader.read(file,source:source,duration:6)
        #expect(index.nearest(1)==0)
        #expect(index.nearest(2)==3)
        let requests=await source.requests
        #expect(requests.count < 15)
        #expect(requests.allSatisfy{$0.lowerBound<300 || $0.lowerBound>UInt64(data.count-512)})
        #expect(await source.bytesRead < 512)
    }
    @Test func rejectsOutOfBoundsPointersAndMultipleVideoTracks()async throws {
        let file=try MediaFile(components:["no-safe-cue.mkv"])
        for data in [matroskaFixture(secondVideo:true),matroskaFixture(invalidOffset:true)] {
            await #expect(throws:MKVSyncIndexReader.Failure.unsupported){
                try await MKVSyncIndexReader.read(file,source:MatroskaFixtureSource(data),duration:6)
            }
        }
    }
    @Test func blockContentsAreNotScannedToValidateCandidate()async throws {
        let file=try MediaFile(components:["metadata-candidate.mkv"])
        for data in [matroskaFixture(firstKey:false),matroskaFixture(group:true,referenced:true),matroskaFixture(incorrectTime:true)] {
            let index=try await MKVSyncIndexReader.read(file,source:MatroskaFixtureSource(data),duration:6)
            #expect(index.nearest(1)==0)
            #expect(index.nearest(2) != nil)
        }
    }
    @Test func fractionalMicrosecondCandidateDoesNotRoundBackward()async throws {
        let file=try MediaFile(components:["small-tick.mkv"])
        let index=try await MKVSyncIndexReader.read(file,source:MatroskaFixtureSource(matroskaFixture(incorrectTime:true,scale:333_333)),duration:6)
        let position=try #require(index.nearest(1))
        let time=try #require(index.exactTime(at:position))
        #expect(time.microsecondsAtOrAfter==1_000_333)
        #expect(Double(try #require(time.microsecondsAtOrAfter))/1_000_000 >= position)
    }
    @Test func absentCueTargetIsNotRecoveredByScanningMedia()async throws {
        let file=try MediaFile(components:["no-cues.mkv"])
        let source=MatroskaFixtureSource(matroskaFixture(includeCues:false))
        await #expect(throws:MKVSyncIndexReader.Failure.unsupported){
            try await MKVSyncIndexReader.read(file,source:source,duration:6)
        }
        #expect(await source.bytesRead < 1024)
    }
}
