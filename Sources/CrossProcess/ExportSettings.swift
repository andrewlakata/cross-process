import ColorPipeline
import SwiftUI

extension ExportOptions {
    static let formatKey = "exportFormat", qualityKey = "exportQuality", colorSpaceKey = "exportColorSpace"
    static let sizeKey = "exportSize", longEdgeKey = "exportLongEdge"
    static let cameraDataKey = "exportCameraData", ratingKey = "exportRating"
    static let locationKey = "exportLocation"
    static let nameTemplateKey = "exportNameTemplate", nameNumberStartKey = "exportNameNumberStart"

    /// As last set in the export panel.
    static var saved: ExportOptions {
        let d = UserDefaults.standard
        var o = ExportOptions()
        if let f = d.string(forKey: formatKey).flatMap(Format.init) { o.format = f }
        if let c = d.string(forKey: colorSpaceKey).flatMap(ColorSpace.init) { o.colorSpace = c }
        if d.object(forKey: qualityKey) != nil { o.quality = d.double(forKey: qualityKey) }
        if let s = d.string(forKey: sizeKey).flatMap(Size.init) { o.size = s }
        if d.object(forKey: longEdgeKey) != nil { o.longEdge = max(1, d.integer(forKey: longEdgeKey)) }
        if let c = d.string(forKey: cameraDataKey).flatMap(CameraData.init) { o.cameraData = c }
        // One choice in the panel for both.
        if d.object(forKey: ratingKey) != nil {
            o.includeRating = d.bool(forKey: ratingKey)
            o.includeFlag = o.includeRating
        }
        if d.object(forKey: locationKey) != nil { o.includeLocation = d.bool(forKey: locationKey) }
        var n = ExportNaming()
        if let t = d.string(forKey: nameTemplateKey) { n.template = t }
        if d.object(forKey: nameNumberStartKey) != nil { n.numberStart = d.integer(forKey: nameNumberStartKey) }
        o.naming = n
        return o
    }
}

/// The panel's export view: file type, colour space, quality and size, then Export.
/// The settings are kept for the next export, here or from File ▸ Export
/// Photo (⌘E).
struct ExportSettings: View {
    @Bindable var model: DevelopModel
    @AppStorage(ExportOptions.formatKey) private var format = ExportOptions.Format.jpeg
    @AppStorage(ExportOptions.colorSpaceKey) private var colorSpace = ExportOptions.ColorSpace.displayP3
    @AppStorage(ExportOptions.qualityKey) private var quality = 0.9
    @AppStorage(ExportOptions.sizeKey) private var size = ExportOptions.Size.full
    @AppStorage(ExportOptions.longEdgeKey) private var longEdge = 3000
    @AppStorage(ExportOptions.cameraDataKey) private var cameraData = ExportOptions.CameraData.all
    @AppStorage(ExportOptions.ratingKey) private var includeRating = true
    @AppStorage(ExportOptions.locationKey) private var includeLocation = false
    @AppStorage(ExportOptions.nameTemplateKey) private var nameTemplate = ExportNaming.defaultTemplate
    @AppStorage(ExportOptions.nameNumberStartKey) private var nameNumberStart = 1

    private var options: ExportOptions {
        ExportOptions(format: format, colorSpace: colorSpace, quality: quality, size: size, longEdge: longEdge, cameraData: cameraData,
                      includeRating: includeRating, includeFlag: includeRating, includeLocation: includeLocation,
                      naming: naming)
    }

    private var naming: ExportNaming {
        ExportNaming(template: nameTemplate, numberStart: nameNumberStart)
    }

    var body: some View {
        TitledSection("Format") {
            Picker("Format", selection: $format) {
                Text("JPEG").tag(ExportOptions.Format.jpeg)
                Text("HEIC").tag(ExportOptions.Format.heic)
                Text("TIFF").tag(ExportOptions.Format.tiff)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Picker("Color space", selection: $colorSpace) {
                Text("Display P3").tag(ExportOptions.ColorSpace.displayP3)
                Text("sRGB").tag(ExportOptions.ColorSpace.sRGB)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Display P3 keeps the widest colours; sRGB is safest for the web and other people's screens")
            if format.isLossy {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Quality")
                        Spacer()
                        Text("\(Int((quality * 100).rounded()))").monospacedDigit().foregroundStyle(.secondary)
                    }
                    ResettableSlider(value: Binding(get: { quality * 100 },
                                                    set: { quality = min(100, max(0, $0.rounded())) / 100 }),
                                     range: 0...100, reset: { quality = 0.9 })
                }
            }
            Text(formatNote).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        TitledSection("Size") {
            Picker("Size", selection: $size) {
                Text("Full size").tag(ExportOptions.Size.full)
                Text("6 MP").tag(ExportOptions.Size.megapixels6)
                Text("12 MP").tag(ExportOptions.Size.megapixels12)
                Text("Custom long edge").tag(ExportOptions.Size.longEdge)
            }
            .pickerStyle(.menu)
            if size == .longEdge {
                LabeledContent("Long edge") {
                    HStack(spacing: 4) {
                        TextField("Long edge", value: $longEdge, format: .number.grouping(.never))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Text("px").foregroundStyle(.secondary)
                    }
                }
            }
            if let outcome = outcome {
                Text(outcome).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        TitledSection("File Name") {
            // As import's file names: text with short codes.
            HStack(alignment: .firstTextBaseline) {
                // The whole row, wrapping: a template outgrows a narrow panel.
                TextField("Name", text: Binding(get: { nameTemplate }, set: { nameTemplate = $0.filter { !$0.isNewline } }),
                          prompt: Text(ExportNaming.defaultTemplate), axis: .vertical)
                    .labelsHidden()
                    .font(.system(size: 11, design: .monospaced))
                    .multilineTextAlignment(.leading)
                    .lineLimit(1...4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Menu("Insert") {
                    ForEach(ExportNaming.codes, id: \.code) { item in
                        Button("\(item.title)   \(item.code)") { nameTemplate += item.code }
                    }
                }
                .fixedSize()
            }
            if naming.usesNumber {
                LabeledContent("Numbers start at") {
                    TextField("Numbers start at", value: $nameNumberStart, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                }
            }
            if let example = nameExample {
                Text(example).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        TitledSection("Metadata") {
            Toggle("Rating & flags", isOn: $includeRating)
                .help("The photo's stars, and whether it's a pick or a reject")
            Toggle("Location (GPS)", isOn: $includeLocation)
            Picker("Camera data", selection: $cameraData) {
                Text("All").tag(ExportOptions.CameraData.all)
                Text("Without serial numbers").tag(ExportOptions.CameraData.withoutSerials)
                Text("None").tag(ExportOptions.CameraData.none)
            }
            .pickerStyle(.menu)
            Text(metadataNote).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Section {
            Button {
                model.exportSelected(options)
            } label: {
                Label(model.exporting ? "Exporting…"
                      : model.selectedCount > 1 ? "Export \(model.selectedCount) Photos…" : "Export…",
                      systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .prominentButton()
            .controlSize(.large)
            .disabled(model.selection == nil || model.exporting)
            .help("Export the selected photos with their edits (⌘E)")
            if model.exporting {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if let notice = model.exportNotice {
                VStack(alignment: .leading, spacing: 6) {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.lastExport != nil, notice.hasPrefix("Exported") {
                        Button("Show in Finder") { model.showLastExport() }.controlSize(.small)
                    }
                }
            }
        }
    }

    /// What the selected photo would be called, with its capture date as
    /// the open photo's information has it.
    private var nameExample: String? {
        guard let url = model.selection else { return nil }
        let count = max(model.selectedCount, 1)
        let stem = naming.isPlain ? url.photoStem
            : naming.name(stem: url.photoStem, captured: model.metadata?.captureDate, exported: Date(),
                          index: 0, count: count)
        let name = url.lastPathComponent + " → " + stem + "." + format.fileExtension
        return count > 1 ? "First of \(count): \(name)" : name
    }

    private var formatNote: String {
        let space = colorSpace.name
        let file = switch format {
        case .jpeg: "8-bit, \(space). Opens anywhere."
        case .heic: "10-bit, \(space). About half a JPEG's size; opens on Apple devices and most current apps."
        case .tiff: "16-bit, \(space), LZW compressed. For further work elsewhere."
        }
        return colorSpace == .sRGB ? file + " Colours outside sRGB are brought in smoothly." : file
    }

    private var metadataNote: String {
        switch cameraData {
        case .all: "Camera, lens, exposure and capture time, with the body and lens serial numbers."
        case .withoutSerials: "Camera, lens, exposure and capture time; no serial numbers or owner name."
        case .none: "No camera, lens, exposure or capture time. A copyright set in the camera stays."
        }
    }

    /// What this photo comes out as, from its raw's size.
    private var outcome: String? {
        guard let m = model.metadata, m.rawWidth > 0, m.rawHeight > 0 else { return nil }
        let long = max(m.rawWidth, m.rawHeight), short = min(m.rawWidth, m.rawHeight)
        let out = options.outputSize(width: long, height: short)
        let mp = Double(out.width * out.height) / 1_000_000
        return String(format: "About %d × %d px, %.1f MP", out.width, out.height, mp)
    }
}
