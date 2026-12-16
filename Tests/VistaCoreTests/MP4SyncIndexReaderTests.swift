import Foundation
import Testing
@testable import VistaCore

private actor IndexBytes:MediaByteSource {
    let data:Data
    var reads=[Range<UInt64>]()
    init(_ data:Data){self.data=data}
    func fileSize(for file:MediaFile) async throws -> UInt64 {UInt64(data.count)}
    func read(_ file:MediaFile,range:Range<UInt64>) async throws -> Data {
        reads.append(range)
        return data.subdata(in:Int(range.lowerBound)..<Int(range.upperBound))
    }
}
private func word(_ n:UInt32)->Data {
    Data([UInt8(truncatingIfNeeded:n>>24),UInt8(truncatingIfNeeded:n>>16),UInt8(truncatingIfNeeded:n>>8),UInt8(truncatingIfNeeded:n)])
}
private func words(_ words:[UInt32])->Data {words.reduce(into:Data()){$0.append(word($1))}}
private func box(_ type:String,_ payload:Data)->Data {
    word(UInt32(payload.count+8))+Data(type.utf8)+payload
}
private func extendedBox(_ type:String,_ payload:Data)->Data {
    word(1)+Data(type.utf8)+word(0)+word(UInt32(payload.count+16))+payload
}
private func fixture(sync:[UInt32]=[1,4,7],fragmented:Bool=false,mismatchedOffsets:Bool=false,movieScale:UInt32=1000,mediaScale:UInt32=1000,twoEmptyEdits:Bool=false)->(Data,Range<UInt64>) {
    let ftyp=box("ftyp",Data("isom".utf8)+word(0))
    let payload=Data(repeating:0xa5,count:2101)
    let mdat=extendedBox("mdat",payload)
    let first=ftyp.count+16
    let movieHeader=box("mvhd",words([0,0,0,movieScale,10000]))
    let mediaHeader=box("mdhd",words([0,0,0,mediaScale,8000]))
    let video=box("hdlr",words([0,0])+Data("vide".utf8))
    // One empty edit of 0.5 s, then unit-rate media starting at 100 ms.
    let edit=box("edts",box("elst",words(twoEmptyEdits ? [0,3,200,.max,65536,300,.max,65536,7500,100,65536] : [0,2,500,.max,65536,7500,100,65536])))
    let stamps=box("stts",words([0,2,4,1000,4,500]))
    let offsets=box("ctts",words([0x01000000,3,2,100,2,UInt32(bitPattern:-100),mismatchedOffsets ? 3:4,0]))
    let index=box("stss",words([0,UInt32(sync.count)]+sync))
    let videoMedia=box("mdia",mediaHeader+video+box("minf",box("stbl",stamps+offsets+index)))
    let movie=extendedBox("moov",movieHeader+box("trak",edit+videoMedia)+(fragmented ? box("mvex",Data()):Data()))
    return (ftyp+mdat+movie,UInt64(first)..<UInt64(first+payload.count))
}

struct MP4SyncIndexReaderTests {
    @Test func readsOnlyMetadataAndResolvesDecodeCompositionAndEditTime() async throws {
        let (data,media)=fixture(),source=IndexBytes(data)
        let file=try MediaFile(components:["sync-table.mp4"])
        let index=try await MP4SyncIndexReader.read(file,source:source,duration:8)
        // Samples 1, 4, 7: presentation timestamps 0.1, 2.9, 5.0 before editing.
        for (seek,expected) in [(0.0,0.5),(4.0,3.3),(7.0,5.4)] {
            let actual=try #require(index.nearest(seek))
            #expect(abs(actual-expected)<0.00001)
        }
        let reads=await source.reads
        #expect(!reads.contains{$0.overlaps(media)})
        #expect(reads.count<10)
    }
    @Test func exactTimestampKeepsMediaAndMovieClocksThroughTwoEmptyEdits()async throws {
        let file=try MediaFile(components:["rational.mp4"])
        let index=try await MP4SyncIndexReader.read(file,source:IndexBytes(fixture(movieScale:1001,mediaScale:44100,twoEmptyEdits:true).0),duration:8)
        let first=try #require(index.nearest(0))
        let second=try #require(index.nearest(0.563))
        let exactFirst=try #require(index.exactTime(at:first))
        let exactSecond=try #require(index.exactTime(at:second))
        #expect(exactFirst.value==500 && exactFirst.timescale==1001)
        // (2900 - 100)/44100 + (200 + 300)/1001 = 5072/9009.
        #expect(exactSecond.value==5072 && exactSecond.timescale==9009)
        #expect(60000 % exactSecond.timescale != 0)
        #expect(index.exactTime(at:0.563)==nil)
    }

    @Test(arguments: [(Int64(66974886),1116.2480999999998),(75675578,1261.259633333333),(90374262,1506.2376999999997),(109269138,1821.1522999999997)])
    func exactIndexNeverReconstructsTheTimeFromAFormerRoundedDownDouble(pair:(Int64,Double))throws {
        let point=try #require(PlaybackSyncTime(value:pair.0,scale:60000))
        let index=try #require(PlaybackSyncIndex(exactTimes:[point],duration:2541))
        var drag=PlaybackScrubInteraction()
        let id=UUID()
        drag.update(pair.1,owner:id,initialPosition:0,syncIndex:index)
        let completed=drag.finishSelection(owner:id)
        let selection=try #require(completed)
        let time=try #require(index.exactTime(at:selection.position))
        #expect(selection.isFast)
        #expect(time.value*60000==pair.0*Int64(time.timescale))
    }

    @Test func duplicateSyncEntriesAndIncompleteTimingAreRejected() async throws {
        let file=try MediaFile(components:["malformed.mp4"])
        for data in [fixture(sync:[1,1,7]).0,fixture(mismatchedOffsets:true).0] {
            await #expect(throws:MP4SyncIndexReader.Failure.invalid) {
                try await MP4SyncIndexReader.read(file,source:IndexBytes(data),duration:8)
            }
        }
    }
    @Test func fragmentedOrTruncatedFilesDoNotEnableSnapMode() async throws {
        let file=try MediaFile(components:["unusable.mp4"])
        await #expect(throws:MP4SyncIndexReader.Failure.unsupported) {
            try await MP4SyncIndexReader.read(file,source:IndexBytes(fixture(fragmented:true).0),duration:8)
        }
        await #expect(throws:MP4SyncIndexReader.Failure.invalid) {
            try await MP4SyncIndexReader.read(file,source:IndexBytes(Data(fixture().0.dropLast())),duration:8)
        }
    }
}

extension MP4SyncIndexReaderTests {
    @Test func classicMOVMayLackFileTypeBoxButStillNeedsValidMovieAndMedia()async throws {
        let classic=Data(fixture().0.dropFirst(16))
        let mov=try MediaFile(components:["classic.mov"]),mp4=try MediaFile(components:["unmarked.mp4"])
        let index=try await MP4SyncIndexReader.read(mov,source:IndexBytes(classic),duration:8)
        #expect(index.nearest(0)==0.5)
        await #expect(throws:MP4SyncIndexReader.Failure.unsupported){
            try await MP4SyncIndexReader.read(mp4,source:IndexBytes(classic),duration:8)
        }
    }
}
