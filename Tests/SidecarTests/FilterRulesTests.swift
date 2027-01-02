import CoreGraphics
import Foundation
import ImageIO
import Sidecar
import Testing
import UniformTypeIdentifiers

@Suite struct FilterRulesTests {
    let calendar = Calendar(identifier: .gregorian)
    let now = ISO8601DateFormatter().date(from: "2027-01-15T12:00:00Z")!

    func photo(_ name: String = "DSC_0001.NEF", stars: Int = 0, flag: PhotoRating.Flag = .none, kind: PhotoFacts.Kind = .raw,
               edited: Bool = false, look: String? = "Standard", takenDaysAgo: Double? = nil,
               camera: String = "NIKON Z 6_2", lens: String = "NIKKOR Z 40mm f/2", iso: Double = 400) -> PhotoFacts {
        PhotoFacts(name: name, kind: kind, rating: PhotoRating(stars: stars, flag: flag), edited: edited, look: look,
                   details: PhotoDetails(taken: takenDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) },
                                         camera: camera, lens: lens, iso: iso, focalLength: 40))
    }

    func matches(_ rule: FilterRule, _ f: PhotoFacts) -> Bool { rule.matches(f, now: now, calendar: calendar) }

    @Test func ratingFlagKindAndEdits() {
        #expect(matches(FilterRule(field: .rating, test: .atLeast, number: 3), photo(stars: 4)))
        #expect(!matches(FilterRule(field: .rating, test: .atLeast, number: 3), photo(stars: 2)))
        #expect(matches(FilterRule(field: .rating, test: .atMost, number: 0), photo(stars: 0)))
        #expect(matches(FilterRule(field: .flag, test: .is, text: "pick"), photo(flag: .pick)))
        #expect(matches(FilterRule(field: .flag, test: .isNot, text: "reject"), photo()))
        #expect(matches(FilterRule(field: .kind, test: .is, text: "jpeg"), photo(kind: .jpeg)))
        #expect(!matches(FilterRule(field: .kind, test: .is, text: "raw"), photo(kind: .jpeg)))
        var copy = photo(); copy.isVirtualCopy = true
        #expect(matches(FilterRule(field: .kind, test: .is, text: "copy"), copy))
        #expect(matches(FilterRule(field: .edited, test: .isNot), photo()))
        #expect(matches(FilterRule(field: .look, test: .is, text: "Color Film"), photo(look: "Color Film")))
        #expect(matches(FilterRule(field: .look, test: .is, text: ""), photo(look: nil)), "no look")
    }

    @Test func textIgnoresCaseAndAccents() {
        #expect(matches(FilterRule(field: .name, test: .contains, text: "dsc_00"), photo()))
        #expect(matches(FilterRule(field: .name, test: .endsWith, text: ".nef"), photo()))
        #expect(!matches(FilterRule(field: .name, test: .beginsWith, text: "0001"), photo()))
        #expect(matches(FilterRule(field: .camera, test: .is, text: "nikon z 6_2"), photo()))
        #expect(matches(FilterRule(field: .lens, test: .doesNotContain, text: "105mm"), photo()))
        #expect(matches(FilterRule(field: .name, test: .contains, text: "  "), photo("x")), "a blank row lets all through")
    }

    @Test func dates() {
        #expect(matches(FilterRule(field: .taken, test: .withinLast, number: 7, unit: .days), photo(takenDaysAgo: 3)))
        #expect(!matches(FilterRule(field: .taken, test: .withinLast, number: 7, unit: .days), photo(takenDaysAgo: 30)))
        #expect(matches(FilterRule(field: .taken, test: .notWithinLast, number: 1, unit: .months), photo(takenDaysAgo: 60)))
        #expect(matches(FilterRule(field: .taken, test: .withinLast, number: 1, unit: .years), photo(takenDaysAgo: 200)))
        let jan1 = ISO8601DateFormatter().date(from: "2027-01-01T12:00:00Z")!
        #expect(matches(FilterRule(field: .taken, test: .after, date: jan1), photo(takenDaysAgo: 3)))
        #expect(matches(FilterRule(field: .taken, test: .before, date: jan1), photo(takenDaysAgo: 30)))
        #expect(!matches(FilterRule(field: .taken, test: .withinLast, number: 7), photo(takenDaysAgo: nil)), "no date, no match")
    }

    @Test func detailsNotReadYetDontMatchACameraRule() {
        var f = photo(); f.details = nil
        #expect(!matches(FilterRule(field: .camera, test: .contains, text: "nikon"), f))
        #expect(matches(FilterRule(field: .rating, test: .atMost, number: 5), f))
    }

    @Test func allOrAny() {
        let rules = [FilterRule(field: .rating, test: .atLeast, number: 4), FilterRule(field: .flag, test: .is, text: "pick")]
        #expect(!FilterRules(rules: rules, matchAll: true).matches(photo(stars: 5), now: now, calendar: calendar))
        #expect(FilterRules(rules: rules, matchAll: false).matches(photo(stars: 5), now: now, calendar: calendar))
        #expect(FilterRules(rules: [FilterRule(field: .camera, test: .contains)]).isActive == false)
        #expect(FilterRules(rules: [FilterRules.blankRow]).isActive == false, "a new row filters nothing")
        #expect(FilterRules(rules: [FilterRule(field: .lens, test: .contains, text: "z")]).needsDetails)
    }

    @Test func suggestionsNarrowAsYouType() {
        let cameras = ["NIKON Z 6_2", "FUJIFILM X-T5", "NIKON D750", "Canon EOS R5"]
        #expect(FilterSuggestions.matching(cameras, typed: "N") == ["NIKON Z 6_2", "NIKON D750"], "no Fujifilm, no Canon")
        #expect(FilterSuggestions.matching(cameras, typed: "nikon d") == ["NIKON D750"])
        #expect(FilterSuggestions.matching(cameras, typed: "x-t") == ["FUJIFILM X-T5"], "a word in it starts so")
        #expect(FilterSuggestions.matching(cameras, typed: "c") == ["Canon EOS R5"])
        #expect(FilterSuggestions.matching(cameras, typed: "") == cameras, "nothing typed: all, in their order")
        #expect(FilterSuggestions.matching(cameras, typed: "ikon").isEmpty, "the middle of a word isn't a start")
        let lenses = ["NIKKOR Z 40mm f/2", "XF23mmF1.4 R", "Z 24-70mm"]
        #expect(FilterSuggestions.matching(lenses, typed: "z") == ["Z 24-70mm", "NIKKOR Z 40mm f/2"], "whole-name starts first")
        #expect(FilterSuggestions.matching(lenses, typed: "70") == ["Z 24-70mm"], "after a dash")
    }

    @Test func switchingFieldKeepsWhatStillFits() {
        let rule = FilterRule(field: .name, test: .beginsWith, text: "DSC")
        let lens = rule.switched(to: .lens)
        #expect(lens.id == rule.id && lens.test == .beginsWith && lens.text == "DSC")
        let rating = rule.switched(to: .rating)
        #expect(rating.test == .atLeast && rating.number == 3)
    }

    /// Filtering a large library is quick enough to redo on every change.
    @Test func aHundredThousandPhotosFilterQuickly() {
        let photos = (0..<100_000).map { i in
            photo("DSC_\(i).NEF", stars: i % 6, flag: i % 7 == 0 ? .pick : .none, takenDaysAgo: Double(i % 900),
                  camera: i % 3 == 0 ? "NIKON Z 6_2" : "NIKON D750", iso: Double(100 << (i % 6)))
        }
        let rules = FilterRules(rules: [FilterRule(field: .rating, test: .atLeast, number: 3),
                                        FilterRule(field: .camera, test: .contains, text: "z 6"),
                                        FilterRule(field: .taken, test: .withinLast, number: 1, unit: .years),
                                        FilterRule(field: .name, test: .doesNotContain, text: "_99")])
        let start = Date()
        let matcher = FilterRules.Matcher(rules, now: now, calendar: calendar)
        let kept = photos.filter { matcher.matches($0) }.count
        let seconds = Date().timeIntervalSince(start)
        let slow = photos.filter { rules.matches($0, now: now, calendar: calendar) }.count
        #expect(kept == slow, "the prepared matcher agrees with the rules one at a time")
        print("filtered 100,000 in \(Int(seconds * 1000)) ms, kept \(kept)")
        #expect(kept > 0)
        #expect(seconds < 0.5, "debug build; a release build is several times faster")
    }

    @Test func detailsComeFromTheHeader() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("details-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = [UInt8](repeating: 128, count: 16 * 16 * 4)
        let ctx = CGContext(data: &bytes, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: "NIKON Z 6_2"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:30 14:05:09",
                                             kCGImagePropertyExifLensModel: "NIKKOR Z 40mm f/2",
                                             kCGImagePropertyExifISOSpeedRatings: [800],
                                             kCGImagePropertyExifFocalLength: 40],
        ]
        CGImageDestinationAddImage(d, ctx.makeImage()!, props as CFDictionary)
        CGImageDestinationFinalize(d)
        let details = try #require(PhotoDetailsStore.read(url))
        #expect(details.camera == "NIKON Z 6_2")
        #expect(details.lens == "NIKKOR Z 40mm f/2")
        #expect(details.iso == 800 && details.focalLength == 40)
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour], from: try #require(details.taken))
        #expect(c.year == 2026 && c.month == 12 && c.day == 30 && c.hour == 14)
        #expect(PhotoDetailsStore.cameraName(make: "FUJIFILM", model: "X-T5") == "FUJIFILM X-T5")
    }

    @Test func theStoreRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PhotoDetailsStore(details: ["/a/b.NEF": PhotoDetails(camera: "X", iso: 100)])
        try store.save(to: url)
        #expect(PhotoDetailsStore.load(from: url) == store)
    }
}
