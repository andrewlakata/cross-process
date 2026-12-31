import Lenses
import AppKit
import Sidecar

/// One undoable change, to one photo or several at once: each photo's edits
/// and rating before and after.
struct UndoStep {
    struct Change<Value> {
        var before: Value
        var after: Value
    }

    var name: String
    var edits: [URL: Change<PhotoEdits>] = [:]
    var ratings: [URL: Change<PhotoRating>] = [:]
    var descriptions: [URL: Change<PhotoDescription>] = [:]
    /// The collections before and after, for a change to them.
    var collections: Change<PhotoCollections>?

    var isEmpty: Bool { edits.isEmpty && ratings.isEmpty && descriptions.isEmpty && collections == nil }

    /// The same change the other way round.
    var reversed: UndoStep {
        UndoStep(name: name,
                 edits: edits.mapValues { Change(before: $0.after, after: $0.before) },
                 ratings: ratings.mapValues { Change(before: $0.after, after: $0.before) },
                 descriptions: descriptions.mapValues { Change(before: $0.after, after: $0.before) },
                 collections: collections.map { Change(before: $0.after, after: $0.before) })
    }
}

/// Undo and redo of photo changes, ⌘Z and ⇧⌘Z. Moving a slider is one step
/// once it rests; resetting, pasting, syncing, choosing a look, rating and
/// flagging are one step each, across every photo they touched. The history
/// is the app's own, grouped step by step: the window's undo manager groups
/// whatever happens in one pass of the event loop, and stays with text
/// fields, which keep their own undo while one has the keyboard.
extension DevelopModel {
    /// How long the controls rest before a change becomes a step: a drag,
    /// or a run of arrow-key nudges, is one step.
    static let undoSettleDelay = Duration.milliseconds(600)

    var undoManager: UndoManager? { history }

    var canUndo: Bool { _ = historyVersion; return history.canUndo }
    var canRedo: Bool { _ = historyVersion; return history.canRedo }
    var undoTitle: String { _ = historyVersion; return history.undoMenuItemTitle }
    var redoTitle: String { _ = historyVersion; return history.redoMenuItemTitle }

    /// Called on every develop change of the open photo.
    func noteEditChange() {
        guard !applyingUndo, undoBaseline != nil else { return }
        undoSettle?.cancel()
        undoSettle = Task { [weak self] in
            try? await Task.sleep(for: Self.undoSettleDelay)
            guard !Task.isCancelled else { return }
            self?.commitEditStep()
        }
    }

    /// Records what changed on the open photo (or `url`, the photo just
    /// left) since the last step.
    func commitEditStep(for url: URL? = nil) {
        undoSettle?.cancel()
        undoSettle = nil
        guard let url = url ?? selection, let before = undoBaseline else { return }
        let after = currentEdits
        undoBaseline = after
        guard !before.sameIntent(as: after) else { return }
        record(UndoStep(name: Self.changeName(from: before, to: after),
                        edits: [url: .init(before: before, after: after)]))
    }

    /// The open photo's controls as they stand are the start of the next step.
    func resetUndoBaseline() {
        undoSettle?.cancel()
        undoSettle = nil
        undoBaseline = selection == nil ? nil : currentEdits
    }

    /// Runs `body` as one step named `name`, over these photos' edits and ratings.
    func undoable(_ name: String, photos urls: [URL], _ body: () -> Void) {
        commitEditStep()
        let unique = Array(Set(urls))
        let editsBefore = Dictionary(uniqueKeysWithValues: unique.map { ($0, editsOf($0)) })
        let ratingsBefore = Dictionary(uniqueKeysWithValues: unique.map { ($0, rating(of: $0)) })
        let describedBefore = descriptions.filter { unique.contains($0.key) }
        body()
        var step = UndoStep(name: name)
        for url in unique {
            let edited = editsOf(url), rated = rating(of: url)
            if let before = editsBefore[url], !before.sameIntent(as: edited) {
                step.edits[url] = .init(before: before, after: edited)
            }
            if let before = ratingsBefore[url], before != rated {
                step.ratings[url] = .init(before: before, after: rated)
            }
            if let before = describedBefore[url], let after = descriptions[url], before != after {
                step.descriptions[url] = .init(before: before, after: after)
            }
        }
        resetUndoBaseline()
        record(step)
    }

    /// Runs `body` as one step named `name`, over the collections.
    func undoableCollections(_ name: String, _ body: () -> Void) {
        commitEditStep()
        let before = albums
        body()
        guard albums != before else { return }
        record(UndoStep(name: name, collections: .init(before: before, after: albums)))
    }

    private func record(_ step: UndoStep) {
        guard !step.isEmpty else { return }
        history.beginUndoGrouping()
        history.registerUndo(withTarget: self) { $0.apply(step.reversed) }
        history.setActionName(step.name)
        history.endUndoGrouping()
        historyVersion += 1
        Self.log("undo step: \(step.name), \(step.edits.count) edited, \(step.ratings.count) rated")
    }

    /// Puts each photo back as `step` says, and registers the way back.
    private func apply(_ step: UndoStep) {
        commitEditStep()
        let undoing = history.isUndoing
        applyingUndo = true
        defer { applyingUndo = false }
        for (url, change) in step.edits {
            if url == selection {
                putOnOpenPhoto(change.after)
            } else {
                edits[url] = change.after
                saveEdits(for: url)
                refreshThumbnailIfShown(url)
            }
        }
        for (url, change) in step.ratings { applyRating(change.after, to: url) }
        for (url, change) in step.descriptions {
            let after = change.after
            applyDescription(to: url) { _ in after }
        }
        if let change = step.collections {
            albums = change.after
            saveAlbums()
            if album != nil { listFolder() }
        }
        resetUndoBaseline()
        history.registerUndo(withTarget: self) { $0.apply(step.reversed) }
        history.setActionName(step.name)
        historyVersion += 1
        let count = Set(step.edits.keys).union(step.ratings.keys).union(step.descriptions.keys).count
        notify((undoing ? "Undo " : "Redo ") + step.name + (count > 1 ? " on \(count) photos" : ""))
        Self.log("\(undoing ? "undid" : "redid") \(step.name)")
    }

    /// ⌘Z and ⇧⌘Z from the key monitor, while no text field has the keyboard.
    func undo() {
        commitEditStep()   // a slider still settling is the step to undo
        guard history.canUndo else { return NSSound.beep() }
        history.undo()
    }

    func redo() {
        commitEditStep()
        guard history.canRedo else { return NSSound.beep() }
        history.redo()
    }

    /// Forgets every step, as when another folder opens.
    func clearHistory() {
        commitEditStep()
        history.removeAllActions()
        historyVersion += 1
    }

    /// What a step changed, for the Edit menu: one control's name, or "Edits".
    static func changeName(from a: PhotoEdits, to b: PhotoEdits) -> String {
        var names: [String] = []
        func check(_ changed: Bool, _ name: String) { if changed, !names.contains(name) { names.append(name) } }
        check(a.exposure != b.exposure, "Exposure")
        check(a.contrast != b.contrast, "Contrast")
        check(a.highlights != b.highlights, "Highlights")
        check(a.shadows != b.shadows, "Shadows")
        check(a.whites != b.whites, "Whites")
        check(a.blacks != b.blacks, "Blacks")
        check(a.grainAmount != b.grainAmount || a.grainSize != b.grainSize, "Grain")
        check(a.recovery != b.recovery, "Highlight Recovery")
        check(a.look != b.look || a.missingLook != b.missingLook, "Profile")
        check(a.lookAmount != b.lookAmount, "Profile Amount")
        let wbA = a.whiteBalancePreset == "As shot" ? nil : [a.temperature, a.tint]
        let wbB = b.whiteBalancePreset == "As shot" ? nil : [b.temperature, b.tint]
        check(a.whiteBalancePreset != b.whiteBalancePreset || wbA != wbB, "White Balance")
        check(a.colorMixer != b.colorMixer, "Selective Color")
        check(a.toneCurve != b.toneCurve, "Tone Curve")
        check(a.blackAndWhite != b.blackAndWhite, "Black & White")
        check(a.saturation != b.saturation, "Saturation")
        check(a.vibrance != b.vibrance, "Vibrance")
        check(a.splitToning != b.splitToning, "Split Toning")
        check(a.sharpening != b.sharpening, "Sharpening")
        check(a.noiseReduction != b.noiseReduction, "Noise Reduction")
        check(a.lens != b.lens, "Lens Corrections")
        check(a.crop != b.crop || a.cropAspect != b.cropAspect || a.cropPortrait != b.cropPortrait, "Crop")
        return names.count == 1 ? names[0] : "Edits"
    }
}

/// For checking undo without touching any photo's files:
/// CROSSPROCESS_UNDO_SELFTEST=1 switches saving off, then on the open photo
/// moves Exposure, resets, undoes and redoes, rates and undoes that, and
/// logs each result (with CROSSPROCESS_LOG=1).
extension DevelopModel {
    func undoSelfTestIfAsked() async {
        guard ProcessInfo.processInfo.environment["CROSSPROCESS_UNDO_SELFTEST"] != nil else { return }
        savingDisabled = true
        for _ in 0..<40 where selection == nil { try? await Task.sleep(for: .milliseconds(250)) }
        try? await Task.sleep(for: .seconds(2))
        guard let url = selection, let undoManager else { return Self.log("undo selftest: no photo") }
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures += 1 }
            Self.log("undo selftest: \(ok ? "ok" : "FAILED") \(what)")
        }
        let start = currentEdits, startRating = rating(of: url)
        exposure = start.exposure + 1
        try? await Task.sleep(for: Self.undoSettleDelay + .milliseconds(200))
        check(undoManager.undoMenuItemTitle == "Undo Exposure", "slider step: \(undoManager.undoMenuItemTitle)")
        resetDevelop()
        check(exposure == 0 && undoManager.undoMenuItemTitle == "Undo Reset", "reset: \(undoManager.undoMenuItemTitle)")
        undo()
        check(exposure == start.exposure + 1, "undo reset brings exposure back: \(exposure)")
        check(undoManager.redoMenuItemTitle == "Redo Reset", "redo offered: \(undoManager.redoMenuItemTitle)")
        undo()
        check(currentEdits.sameIntent(as: start), "undo exposure returns to the start")
        redo()
        check(exposure == start.exposure + 1, "redo exposure")
        redo()
        check(!currentEdits.isEdited(defaultLook: defaultLook(for: selection), defaultLens: defaultLens(for: selection)), "redo reset")
        undo(); undo()
        check(currentEdits.sameIntent(as: start), "back to the start")
        setStars(startRating.stars == 3 ? 4 : 3)
        check(rating(of: url) != startRating, "rated")
        undo()
        check(rating(of: url) == startRating, "undo rating")
        Self.log("undo selftest: done, \(failures) failed")
    }
}
