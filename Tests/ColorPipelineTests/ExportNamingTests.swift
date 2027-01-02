import ColorPipeline
import Foundation
import Testing

@Suite struct ExportNamingTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    let taken = ISO8601DateFormatter().date(from: "2026-12-30T14:05:09Z")!
    let now = ISO8601DateFormatter().date(from: "2027-01-02T09:30:00Z")!

    func name(_ template: String, stem: String = "DSC_0928", captured: Date?? = nil, start: Int = 1,
              index: Int = 0, count: Int = 1) -> String {
        ExportNaming(template: template, numberStart: start)
            .name(stem: stem, captured: captured ?? taken, exported: now, index: index, count: count, calendar: calendar)
    }

    @Test func plainKeepsThePhotosName() {
        #expect(name("{filename}") == "DSC_0928")
        #expect(name("") == "DSC_0928")
        #expect(ExportNaming().isPlain)
    }

    @Test func captureDateCodes() {
        #expect(name("{YYYY}-{MM}-{DD}_{filename}") == "2026-12-30_DSC_0928")
        #expect(name("{filename}_{YY}{MM}{DD}-{hh}{mm}{ss}") == "DSC_0928_261230-140509")
        #expect(ExportNaming(template: "{YYYY}").usesCaptureDate)
        #expect(!ExportNaming(template: "{exportdate} {filename}").usesCaptureDate)
    }

    @Test func exportDateAndOwnText() {
        #expect(name("Iceland {exportdate} {filename} web") == "Iceland 20270102 DSC_0928 web")
    }

    @Test func numbersCountThroughTheExport() {
        #expect(name("Wedding_{n}", index: 0, count: 12) == "Wedding_001")
        #expect(name("Wedding_{n}", index: 11, count: 12) == "Wedding_012")
        #expect(name("{filename}-{n}", start: 998, index: 5, count: 10) == "DSC_0928-1003", "wide enough for the last")
        #expect(ExportNaming(template: "{n}").usesNumber)
    }

    @Test func aDateTheNameHasIsNotAddedTwice() {
        #expect(name("{YYYY}{MM}{DD}-{filename}", stem: "20261230-DSC_0928") == "20261230-DSC_0928", "as on import")
        #expect(name("{YYYY}{MM}{DD}-{filename}", stem: "DSC_0928") == "20261230-DSC_0928")
    }

    @Test func noCaptureDateUsesTheExportsTime() {
        #expect(name("{YYYY}{MM}{DD}", captured: .some(nil)) == "20270102")
    }

    @Test func safeAndNeverEmpty() {
        #expect(name("  ") == "DSC_0928")
        #expect(name("../{filename}") == "-DSC_0928", "no folder climbing, no hidden file")
        #expect(name("a:b/{filename}") == "a-b-DSC_0928")
        #expect(ExportNaming.clean(" ..x\n ") == "x")
    }
}
