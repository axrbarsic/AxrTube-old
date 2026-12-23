import Foundation
import Testing
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrTubeCore

@Suite("Экран боевого режима") struct CombatDeckTests {
    @Test func kilobytesStayKilobytes() {
        #expect(TrafficFormatter.kilobytes(0) == "0 КБ")
        #expect(TrafficFormatter.kilobytes(48_200) == "48 КБ")
        #expect(TrafficFormatter.kilobytes(3_440_000) == "3\u{202F}440 КБ")
        #expect(TrafficFormatter.kilobytes(99_999_499) == "99\u{202F}999 КБ")
        #expect(TrafficFormatter.kilobytes(120_000_000) == "120 МБ")
    }

    @Test func supplyFollowsPlayhead() {
        let ranges = [0.0...100, 200.0...250]
        let here = CombatSupply(ranges: ranges, time: 40, duration: 600, isComplete: false)
        #expect(here.ahead == 60 && here.fraction == 0.25)
        // Перемотали туда, где ничего не скачано.
        #expect(CombatSupply(ranges: ranges, time: 150, duration: 600, isComplete: false).ahead == 0)
        #expect(CombatSupply(ranges: [], time: 10, duration: 0, isComplete: false).fraction == 0)
        let whole = CombatSupply(ranges: [], time: 40, duration: 600, isComplete: true)
        #expect(whole.ahead == 560 && whole.fraction == 1)
    }

    private func box(_ type: String, _ body: [UInt8]) -> [UInt8] { word(body.count + 8) + Array(type.utf8) + body }
    private func word(_ value: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(value >> $0 & 0xFF) } }

    @Test func packetsOfMP4Segment() throws {
        // Размеры лежат после длительностей: флаги 0x301.
        let sizes = [3, 5, 2]
        let trun = box("trun", word(0x301) + word(3) + word(0) + sizes.flatMap { word(1024) + word($0) })
        let moof = box("moof", box("mfhd", word(0) + word(1)) + box("traf", box("tfhd", word(0x20000) + word(1)) + trun))
        let mdat = box("mdat", [0x21, 1, 2, 0x21, 3, 4, 5, 6, 0x21, 7])
        let found = try #require(FragmentedAAC(Data(box("styp", word(0)) + moof + mdat), duration: 3 * 1024 / 44_100))
        #expect(found.packets.map(\.count) == sizes && found.sampleRate == 44_100 && found.channels == 2)
        #expect(FragmentedAAC(Data(moof + mdat.dropLast(4)), duration: 1) == nil)
        #expect(FragmentedAAC(Data([0xFF, 0xF1, 0, 0]), duration: 1) == nil)
    }

    @Test func commonSizeOfPackets() throws {
        let traf = box("traf", box("tfhd", word(0x20010) + word(1) + word(4)) + box("trun", word(0) + word(2)))
        let found = try #require(FragmentedAAC(Data(box("moof", traf) + box("mdat", [1, 2, 3, 4, 5, 6, 7, 8])), duration: 1))
        #expect(found.packets == [Data([1, 2, 3, 4]), Data([5, 6, 7, 8])] && found.channels == 1)
    }
}
