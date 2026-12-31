import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Import

// Synthetic files in temporary folders only: no real cards, no library.

func candidate(_ path: String, _ time: CaptureTime?, size: Int64 = 100, raw: Bool = true) -> ImportCandidate {
    ImportCandidate(source: URL(fileURLWithPath: "/Volumes/CARD/DCIM/" + path), size: size, captureTime: time,
                    fileTime: CaptureTime(year: 2020, month: 1, day: 1), isRaw: raw)
}

@Suite struct CaptureTimeTests {
    @Test func parsesExif() {
        #expect(CaptureTime(exif: "2026:12:26 14:03:22") == CaptureTime(year: 2026, month: 12, day: 26,
                                                                           hour: 14, minute: 3, second: 22))
        #expect(CaptureTime(exif: "0000:00:00 00:00:00") == nil)
        #expect(CaptureTime(exif: "garbage") == nil)
    }

    @Test func offsetsCrossDaysAndYears() {
        let t = CaptureTime(year: 2026, month: 12, day: 31, hour: 22, minute: 30)
        #expect(t.adding(hours: 3) == CaptureTime(year: 2027, month: 1, day: 1, hour: 1, minute: 30))
        #expect(t.adding(hours: -23) == CaptureTime(year: 2026, month: 12, day: 30, hour: 23, minute: 30))
    }

    @Test func earlyHoursFileUnderThePreviousDay() {
        let party = CaptureTime(year: 2027, month: 1, day: 1, hour: 2, minute: 15)
        let day = party.filingDay(dayStartHour: 4)
        #expect((day.year, day.month, day.day) == (2026, 12, 31))
        #expect(day.hour == 2)  // the time itself is unchanged
        let morning = CaptureTime(year: 2027, month: 1, day: 1, hour: 4).filingDay(dayStartHour: 4)
        #expect(morning.day == 1)
        #expect(party.filingDay(dayStartHour: 0).day == 1)
    }
}

@Suite struct ImportPlannerTests {
    let day = CaptureTime(year: 2026, month: 12, day: 26, hour: 14, minute: 3, second: 22)
    func nothingThere(_: String) -> Int64? { nil }

    @Test func aNameThatAlreadyHasTheDateKeepsIt() {
        let plan = ImportPlanner.plan([candidate("Exports/20261226-DSC_1902.NEF", day)], settings: ImportSettings(),
                                      existingSize: nothingThere)
        #expect(plan[0].relativePath == "2026/2026-12/2026-12-26/20261226-DSC_1902.NEF")
    }

    @Test func aDifferentDateInTheNameIsNotTakenForThisOne() {
        // Named for another day: the capture date still goes in front.
        let plan = ImportPlanner.plan([candidate("Exports/20250704-DSC_1902.NEF", day)], settings: ImportSettings(),
                                      existingSize: nothingThere)
        #expect(plan[0].relativePath == "2026/2026-12/2026-12-26/20261226-20250704-DSC_1902.NEF")
    }

    @Test(arguments: [
        ("{filename}-{YYYY}", "DSC_1902-2026", "DSC_1902-2026"),
        ("{filename}-{YYYY}", "DSC_1902", "DSC_1902-2026"),
        ("{YYYY}{MM}{DD}-{filename}", "DSC_1902", "20261226-DSC_1902"),
        ("{YYYY}{MM}{DD}-{filename}", "20261226-DSC_1902", "20261226-DSC_1902"),
        ("{YYYY}{MM}{DD}", "DSC_1902", "20261226"),
        ("trip-{filename}", "trip-DSC_1902", "trip-DSC_1902"),
    ])
    func templatesDoNotRepeatWhatTheNameHas(_ template: String, _ name: String, _ expected: String) {
        #expect(NameTemplate.render(template, day: day, time: day, filename: name) == expected)
    }

    @Test func filesByDateWithTheDefaultName() {
        let plan = ImportPlanner.plan([candidate("100NZ_9/DSC_1902.NEF", day)], settings: ImportSettings(),
                                      existingSize: nothingThere)
        #expect(plan[0].relativePath == "2026/2026-12/2026-12-26/20261226-DSC_1902.NEF")
        #expect(plan[0].status == .new)
    }

    @Test func keepsCameraNamesWhenAsked() {
        var settings = ImportSettings()
        settings.renames = false
        let plan = ImportPlanner.plan([candidate("100NZ_9/DSC_1902.NEF", day)], settings: settings,
                                      existingSize: nothingThere)
        #expect(plan[0].name == "DSC_1902.NEF")
    }

    @Test func rolledOverCountersGetASuffix() {
        let later = CaptureTime(year: 2026, month: 12, day: 26, hour: 18)
        let plan = ImportPlanner.plan([candidate("101NZ_9/DSC_0001.NEF", later), candidate("100NZ_9/DSC_0001.NEF", day)],
                                      settings: ImportSettings(), existingSize: nothingThere)
        #expect(plan.map(\.name) == ["20261226-DSC_0001.NEF", "20261226-DSC_0001-2.NEF"])
    }

    @Test func rawAndJpegKeepOneName() {
        let plan = ImportPlanner.plan([
            candidate("100NZ_9/DSC_0001.NEF", day), candidate("101NZ_9/DSC_0001.NEF", day),
            candidate("101NZ_9/DSC_0001.JPG", day, raw: false),
        ], settings: ImportSettings(), existingSize: nothingThere)
        let names = Dictionary(uniqueKeysWithValues: plan.map { ($0.candidate.source.path, $0.name) })
        #expect(names["/Volumes/CARD/DCIM/101NZ_9/DSC_0001.NEF"] == "20261226-DSC_0001-2.NEF")
        #expect(names["/Volumes/CARD/DCIM/101NZ_9/DSC_0001.JPG"] == "20261226-DSC_0001-2.JPG")
    }

    @Test func sameSizeAtTheDestinationIsAlreadyImported() {
        let path = "2026/2026-12/2026-12-26/20261226-DSC_1902.NEF"
        let plan = ImportPlanner.plan([candidate("100NZ_9/DSC_1902.NEF", day, size: 4096)], settings: ImportSettings(),
                                      existingSize: { $0 == path ? 4096 : nil })
        #expect(plan[0].status == .alreadyImported && plan[0].relativePath == path)
    }

    @Test func aDifferentFileThereIsNeverOverwritten() {
        let path = "2026/2026-12/2026-12-26/20261226-DSC_1902.NEF"
        let plan = ImportPlanner.plan([candidate("100NZ_9/DSC_1902.NEF", day, size: 4096)], settings: ImportSettings(),
                                      existingSize: { $0 == path ? 999 : nil })
        #expect(plan[0].status == .new && plan[0].name == "20261226-DSC_1902-2.NEF")
    }

    @Test func clockOffsetAndDayStartMoveTheFolder() {
        var settings = ImportSettings()
        settings.clockOffsetHours = -9          // camera left on Tokyo time, shot in London
        let plan = ImportPlanner.plan([candidate("a/DSC_1.NEF", CaptureTime(year: 2026, month: 7, day: 2, hour: 3))],
                                      settings: settings, existingSize: nothingThere)
        #expect(plan[0].folder == "2026/2026-07/2026-07-01")
        settings.clockOffsetHours = 0
        settings.dayStartHour = 4
        let late = ImportPlanner.plan([candidate("a/DSC_2.NEF", CaptureTime(year: 2026, month: 7, day: 2, hour: 1))],
                                      settings: settings, existingSize: nothingThere)
        #expect(late[0].relativePath == "2026/2026-07/2026-07-01/20260701-DSC_2.NEF")
    }

    @Test func templatesCannotEscapeTheLibrary() {
        var settings = ImportSettings()
        settings.folderPattern = "../{YYYY}/../x"
        settings.nameTemplate = "a/b:{filename}"
        let plan = ImportPlanner.plan([candidate("a/DSC_1.NEF", day)], settings: settings, existingSize: nothingThere)
        #expect(plan[0].relativePath == "2026/x/a-b-DSC_1.NEF")
    }

    @Test func missingExifUsesTheFileDate() {
        let plan = ImportPlanner.plan([candidate("a/DSC_1.NEF", nil)], settings: ImportSettings(), existingSize: nothingThere)
        #expect(plan[0].folder == "2020/2020-01/2020-01-01")
    }
}

@Suite(.serialized) struct ImportFileTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("import-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func write(_ relative: String, bytes: Int = 300_000, seed: UInt8 = 7) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }).write(to: url)
        return url
    }

    func writeJPEG(_ relative: String, exifDate: String) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let props = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: exifDate]] as CFDictionary
        CGImageDestinationAddImage(dest, image, props)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    @Test func scanFindsPhotosAndReadsTheirDates() throws {
        _ = try writeJPEG("card/DCIM/100NZ_9/DSC_0002.JPG", exifDate: "2026:12:26 09:15:00")
        _ = try write("card/DCIM/100NZ_9/DSC_0001.NEF")
        _ = try write("card/DCIM/100NZ_9/._DSC_0001.NEF", bytes: 4096)
        _ = try write("card/DCIM/100NZ_9/notes.txt", bytes: 10)

        let rawsOnly = ImportScanner.scan(root.appendingPathComponent("card"), includeJPEGs: false)
        #expect(rawsOnly.map { $0.source.lastPathComponent } == ["DSC_0001.NEF"])
        #expect(rawsOnly[0].captureTime == nil)   // not a real raw: the file date stands in

        let all = ImportScanner.scan(root.appendingPathComponent("card"), includeJPEGs: true)
        let jpeg = try #require(all.first { $0.source.pathExtension == "JPG" })
        #expect(jpeg.captureTime == CaptureTime(year: 2026, month: 12, day: 26, hour: 9, minute: 15))
        #expect(!jpeg.isRaw)
    }

    @Test func copiesVerifyAndLeaveTheSourceAlone() throws {
        let source = try write("card/DCIM/100NZ_9/DSC_0001.NEF", bytes: 20_000_000)
        let before = try Data(contentsOf: source)
        let library = root.appendingPathComponent("library"), backup = root.appendingPathComponent("backup")
        let plan = ImportPlanner.plan(ImportScanner.scan(root.appendingPathComponent("card"), includeJPEGs: false),
                                      settings: ImportSettings(), existingSize: { _ in nil })
        var reports: [ImportProgress] = []
        let outcomes = ImportCopier.run(plan, libraryRoot: library, backupRoot: backup, progress: { reports.append($0) })
        #expect(outcomes[plan[0].id] == .imported, "\(outcomes)")

        let copied = library.appendingPathComponent(plan[0].relativePath)
        #expect(try Data(contentsOf: copied) == before)
        #expect(try Data(contentsOf: backup.appendingPathComponent(plan[0].relativePath)) == before)
        #expect(try Data(contentsOf: source) == before)
        let folder = try FileManager.default.contentsOfDirectory(atPath: copied.deletingLastPathComponent().path)
        #expect(folder == [copied.lastPathComponent])   // no temporary file left behind
        let dates = try [source, copied].map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        #expect(abs(dates[0]!.timeIntervalSince(dates[1]!)) < 0.001)
        #expect(reports.last?.filesDone == 1 && reports.last?.bytesDone == 20_000_000)
    }

    @Test func neverOverwritesAndSkipsWhatIsThere() throws {
        let source = try write("card/DSC_0001.NEF")
        let target = try write("library/existing.NEF", seed: 99)
        let original = try Data(contentsOf: target)
        #expect(throws: ImportError.self) { try ImportCopier.copyVerified(source, to: target) }
        #expect(try Data(contentsOf: target) == original)

        let skip = PlannedFile(candidate: candidate("x/DSC_0001.NEF", nil), folder: "", name: "x.NEF",
                               status: .alreadyImported)
        let outcomes = ImportCopier.run([skip], libraryRoot: root.appendingPathComponent("library"), backupRoot: nil)
        #expect(outcomes[skip.id] == .skipped)
    }

    @Test func cancelStopsBetweenFiles() throws {
        _ = try write("card/a/DSC_0001.NEF")
        _ = try write("card/a/DSC_0002.NEF")
        let plan = ImportPlanner.plan(ImportScanner.scan(root.appendingPathComponent("card"), includeJPEGs: false),
                                      settings: ImportSettings(), existingSize: { _ in nil })
        var copied = 0
        let outcomes = ImportCopier.run(plan, libraryRoot: root.appendingPathComponent("library"), backupRoot: nil,
                                        progress: { copied = $0.filesDone }, isCancelled: { copied >= 1 })
        #expect(outcomes.values.filter { $0 == .imported }.count == 1)
    }
}

/// Finding photos already in the library under another name or folder.
extension ImportFileTests {
    private func plan(_ card: [ImportCandidate]) -> [PlannedFile] {
        let library = root.appendingPathComponent("lib")
        let index = LibraryIndex(root: library)
        return ImportPlanner.plan(card, settings: ImportSettings()) { relative in
            let attributes = try? FileManager.default.attributesOfItem(atPath: library.appendingPathComponent(relative).path)
            return (attributes?[.size] as? NSNumber)?.int64Value
        } existingCopy: { index.copy(of: $0) }
    }

    private func onCard(_ url: URL, bytes: Int) -> ImportCandidate {
        ImportCandidate(source: url, size: Int64(bytes), captureTime: CaptureTime(year: 2026, month: 12, day: 27),
                        fileTime: CaptureTime(Date()), isRaw: url.pathExtension.uppercased() != "JPG")
    }

    @Test func aPhotoRenamedAndMovedInTheLibraryIsAlreadyImported() throws {
        let raw = try write("card/DCIM/DSC_0001.NEF", bytes: 900_000)
        _ = try write("lib/old/2025-trip/beach-sunset.nef", bytes: 900_000)
        _ = try write("lib/old/2025-trip/.hidden.NEF", bytes: 900_000)
        let planned = plan([onCard(raw, bytes: 900_000)])
        #expect(planned[0].status == .alreadyImported)
        #expect(planned[0].relativePath == "old/2025-trip/beach-sunset.nef")
    }

    @Test func theSameSizeWithOtherContentsIsNew() throws {
        let raw = try write("card/DCIM/DSC_0002.NEF", bytes: 900_000, seed: 1)
        _ = try write("lib/2026/other.NEF", bytes: 900_000, seed: 2)
        let planned = plan([onCard(raw, bytes: 900_000)])
        #expect(planned[0].status == .new)
        #expect(planned[0].relativePath == "2026/2026-12/2026-12-27/20261227-DSC_0002.NEF")
    }

    @Test func aDifferentKindOfFileIsNotACopy() throws {
        let raw = try write("card/DCIM/DSC_0003.NEF", bytes: 50_000)
        _ = try write("lib/2026/DSC_0003.dng", bytes: 50_000)   // same bytes, other extension
        #expect(plan([onCard(raw, bytes: 50_000)])[0].status == .new)
    }

    @Test func smallFilesAreComparedWhole() throws {
        let jpeg = try write("card/DCIM/DSC_0004.JPG", bytes: 70_000, seed: 3)
        _ = try write("lib/a/x.jpg", bytes: 70_000, seed: 4)
        _ = try write("lib/b/y.jpg", bytes: 70_000, seed: 3)
        let planned = plan([onCard(jpeg, bytes: 70_000)])
        #expect(planned[0].relativePath == "b/y.jpg")
    }

    @Test func importingSkipsWhatIsAlreadyThere() throws {
        let raw = try write("card/DCIM/DSC_0005.NEF", bytes: 600_000)
        _ = try write("lib/elsewhere/kept.NEF", bytes: 600_000)
        let planned = plan([onCard(raw, bytes: 600_000)])
        let outcomes = ImportCopier.run(planned, libraryRoot: root.appendingPathComponent("lib"), backupRoot: nil)
        #expect(outcomes[raw] == .skipped)
        #expect(LibraryIndex(root: root.appendingPathComponent("lib")).count == 1, "nothing copied")
    }
}

@Suite struct YearFolderTests {
    let settings = ImportSettings()

    @Test func aYearNamedLibraryFilesFromTheFolderItIsIn() {
        let library = URL(fileURLWithPath: "/Volumes/Archive/2025", isDirectory: true)
        #expect(ImportPlanner.filingRoot(for: library, settings: settings).path == "/Volumes/Archive")
        // Any other name, or a pattern that doesn't start with the year: the library folder itself.
        let photos = URL(fileURLWithPath: "/Volumes/Archive/Photos", isDirectory: true)
        #expect(ImportPlanner.filingRoot(for: photos, settings: settings).path == photos.path)
        var byMonth = settings
        byMonth.folderPattern = "{YYYY}-{MM}/{YYYY}-{MM}-{DD}"
        #expect(ImportPlanner.filingRoot(for: library, settings: byMonth).path == library.path)
    }

    @Test func onlyAYearCounts() {
        for name in ["2025", "1999", "2100"] {
            #expect(ImportPlanner.yearNamed(URL(fileURLWithPath: "/a/\(name)")))
        }
        for name in ["2025-07", "25", "12345", "1850", "Wedding", "２０２５"] {
            #expect(!ImportPlanner.yearNamed(URL(fileURLWithPath: "/a/\(name)")))
        }
    }

    @Test func thatYearsPhotosGetNoSecondYearLevelAndOtherYearsGoBesideIt() {
        let library = URL(fileURLWithPath: "/Volumes/Archive/2025", isDirectory: true)
        let filing = ImportPlanner.filingRoot(for: library, settings: settings)
        let plan = ImportPlanner.plan([candidate("/DCIM/A.NEF", CaptureTime(year: 2025, month: 7, day: 4, hour: 9)),
                                       candidate("/DCIM/B.NEF", CaptureTime(year: 2024, month: 3, day: 1, hour: 9))],
                                      settings: settings, existingSize: { _ in nil })
        let folders = Dictionary(uniqueKeysWithValues: plan.map { ($0.candidate.source.lastPathComponent, $0.folder) })
        #expect(filing.appendingPathComponent(folders["A.NEF"]!).path == "/Volumes/Archive/2025/2025-07/2025-07-04")
        #expect(filing.appendingPathComponent(folders["B.NEF"]!).path == "/Volumes/Archive/2024/2024-03/2024-03-01")
        #expect(ImportPlanner.displayFolder(folders["A.NEF"]!, library: library, filingRoot: filing) == "2025-07/2025-07-04")
        #expect(ImportPlanner.displayFolder(folders["B.NEF"]!, library: library, filingRoot: filing)
                == "2024/2024-03/2024-03-01 (beside 2025)")
    }
}
