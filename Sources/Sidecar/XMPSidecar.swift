import Foundation

public enum XMPSidecarError: Error, Equatable, CustomStringConvertible {
    /// There is a sidecar, but not one this app can read; it is not touched.
    case unreadable

    public var description: String { "the XMP sidecar is not readable XMP, so it was left unchanged" }
}

/// A photo's star rating and flag.
public struct PhotoRating: Equatable, Hashable, Sendable {
    public enum Flag: Equatable, Hashable, Sendable { case none, pick, reject }

    /// 0...5.
    public var stars: Int
    public var flag: Flag

    public init(stars: Int = 0, flag: Flag = .none) {
        self.stars = max(0, min(5, stars))
        self.flag = flag
    }

    public static let unrated = PhotoRating()
}

/// Ratings and flags in the standard XMP sidecar other apps read
/// (`DSC_1902.xmp` beside `DSC_1902.NEF`, the name Lightroom, Bridge and
/// darktable use; a raw + JPEG pair shares it).
///
/// Stars are `xmp:Rating`; a reject is `xmp:Rating="-1"`, the XMP convention
/// Bridge and darktable follow, so rejecting clears the stars. XMP has no
/// standard pick flag, so a pick is `crossprocess:Pick="True"`.
///
/// Writing changes only those two properties: everything else in an existing
/// sidecar, such as another app's develop settings, is kept as it is.
public enum XMPSidecar {
    static let xmpNS = "http://ns.adobe.com/xap/1.0/"
    static let rdfNS = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    public static let appNS = "http://ns.cross-process.org/xmp/1.0/"

    /// The sidecar for a raw: an existing one under its own name (`.XMP` from
    /// a camera or another app stays `.XMP`), or a new `<stem>.xmp`.
    public static func url(for raw: URL) -> URL {
        let folder = raw.deletingLastPathComponent()
        let stem = raw.deletingPathExtension().lastPathComponent
        for ext in ["xmp", "XMP"] {
            let candidate = folder.appendingPathComponent(stem + "." + ext, isDirectory: false)
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            // On a case-insensitive disk either spelling finds the file; use the name it really has.
            if let name = try? candidate.resourceValues(forKeys: [.nameKey]).name {
                return folder.appendingPathComponent(name, isDirectory: false)
            }
            return candidate
        }
        return folder.appendingPathComponent(stem + ".xmp", isDirectory: false)
    }

    /// Unrated if there is no sidecar or it cannot be read.
    public static func readRating(for raw: URL) -> PhotoRating {
        guard let data = try? Data(contentsOf: url(for: raw)) else { return .unrated }
        return rating(in: data)
    }

    /// Writes atomically. Reads the file again right before writing, so a
    /// change made elsewhere in the meantime is kept, not overwritten.
    /// Creates no file for an unrated photo that has none.
    public static func write(_ rating: PhotoRating, for raw: URL) throws {
        try update(for: raw, createIf: rating != .unrated) { write(rating, with: $0); return true }
    }

    /// Serialises every read-change-write of a sidecar in this process, so a
    /// rating and a develop save made at the same moment both land.
    private static let lock = NSLock()

    /// Changes some properties of the photo's sidecar, keeping the rest.
    /// Leaves a sidecar it cannot read alone (throws `unreadable`).
    public static func update(for raw: URL, createIf create: Bool = true, _ body: (Editor) throws -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let target = url(for: raw)
        let existing = try? Data(contentsOf: target)
        if existing == nil && !create { return }
        var changed = true
        let data = try updating(existing) { changed = try body($0) }
        if changed { try data.write(to: target, options: .atomic) }
    }

    /// Sets properties on a sidecar's descriptions.
    public struct Editor {
        let descriptions: [XMLElement]

        /// A property's text, from any description.
        public func value(of name: String, ns: String) -> String? {
            descriptions.lazy.compactMap { XMPSidecar.value(of: name, ns: ns, in: $0) }.first
        }

        /// nil removes the property wherever it is.
        public func set(_ name: String, prefix: String, ns: String, to value: CameraRawXMP.Value?) {
            switch value {
            case nil: XMPSidecar.set(name, prefix: prefix, ns: ns, to: nil, in: descriptions)
            case .text(let text)?: XMPSidecar.set(name, prefix: prefix, ns: ns, to: text, in: descriptions)
            case .list(let items)?: XMPSidecar.setList(name, prefix: prefix, ns: ns, to: items, in: descriptions)
            case .element(let text)?: XMPSidecar.setElement(name, prefix: prefix, ns: ns, to: text, in: descriptions)
            }
        }
    }

    // MARK: - XMP

    static func rating(in data: Data) -> PhotoRating {
        guard let doc = try? XMLDocument(data: data, options: [.nodePreserveAll]) else { return .unrated }
        let descriptions = self.descriptions(doc)
        let ratingText = descriptions.lazy.compactMap { value(of: "Rating", ns: xmpNS, in: $0) }.first
        let pickText = descriptions.lazy.compactMap { value(of: "Pick", ns: appNS, in: $0) }.first
        let value = ratingText.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { Int($0) } ?? 0
        if value < 0 { return PhotoRating(flag: .reject) }
        let pick = pickText.map { ["true", "1", "yes"].contains($0.lowercased()) } ?? false
        return PhotoRating(stars: value, flag: pick ? .pick : .none)
    }

    /// Every property of one namespace, by local name (attributes and
    /// elements, in any description). Throws `unreadable` for a file that
    /// isn't XMP.
    static func properties(in data: Data, ns: String) throws -> [String: String] {
        guard let doc = try? XMLDocument(data: data, options: [.nodePreserveAll]) else { throw XMPSidecarError.unreadable }
        var out: [String: String] = [:]
        for d in descriptions(doc) {
            for attribute in d.attributes ?? [] where attribute.uri == ns {
                if let name = attribute.localName, out[name] == nil { out[name] = attribute.stringValue }
            }
            for case let child as XMLElement in d.children ?? [] where child.uri == ns {
                if let name = child.localName, out[name] == nil { out[name] = child.stringValue }
            }
        }
        return out
    }

    static func updating(_ existing: Data?, with rating: PhotoRating) throws -> Data {
        try updating(existing) { write(rating, with: $0) }
    }

    static func updating(_ existing: Data?, _ body: (Editor) throws -> Void) throws -> Data {
        let doc: XMLDocument
        if let existing {
            // A file we cannot parse belongs to someone else: leave it alone.
            guard let parsed = try? XMLDocument(data: existing, options: [.nodePreserveAll]),
                  !descriptions(parsed).isEmpty
            else { throw XMPSidecarError.unreadable }
            doc = parsed
        } else {
            doc = try XMLDocument(xmlString: emptyPacket, options: [.nodePreserveAll])
        }
        try body(Editor(descriptions: descriptions(doc)))
        var data = doc.xmlData(options: [.nodePreserveAll])
        // Foundation adds an XML declaration; XMP sidecars usually start at the packet.
        let hadDeclaration = existing.map { String(decoding: $0.prefix(64), as: UTF8.self).contains("<?xml") } ?? false
        if !hadDeclaration, let text = String(data: data, encoding: .utf8), text.hasPrefix("<?xml"),
           let end = text.range(of: "?>") {
            data = Data(text[end.upperBound...].drop(while: \.isNewline).utf8)
        }
        return data
    }

    private static func write(_ rating: PhotoRating, with editor: Editor) {
        let stars = rating.flag == .reject ? "-1" : String(rating.stars)
        editor.set("Rating", prefix: "xmp", ns: xmpNS, to: .text(stars))
        editor.set("Pick", prefix: "crossprocess", ns: appNS, to: rating.flag == .pick ? .text("True") : nil)
    }

    static func descriptions(_ doc: XMLDocument) -> [XMLElement] {
        ((try? doc.nodes(forXPath: "//*[local-name()='Description']")) ?? []).compactMap { $0 as? XMLElement }
            .filter { $0.uri == rdfNS }
    }

    /// A property written either as an attribute or as a child element.
    private static func value(of name: String, ns: String, in element: XMLElement) -> String? {
        if let attribute = element.attribute(forLocalName: name, uri: ns) { return attribute.stringValue }
        return element.elements(forLocalName: name, uri: ns).first?.stringValue
    }

    /// Sets a property where it already is (attribute or element, in any
    /// description), or as an attribute of the first description. nil removes it.
    private static func set(_ name: String, prefix: String, ns: String, to value: String?, in descriptions: [XMLElement]) {
        var done = false
        for d in descriptions {
            if let attribute = d.attribute(forLocalName: name, uri: ns) {
                if let value, !done { attribute.stringValue = value; done = true } else { d.removeAttribute(forName: attribute.name ?? "") }
            }
            for child in d.elements(forLocalName: name, uri: ns) {
                if let value, !done { child.stringValue = value; done = true } else { child.detach() }
            }
        }
        guard let value, !done, let first = descriptions.first else { return }
        let qualified = qualifiedName(name, prefix: prefix, ns: ns, on: first)
        first.addAttribute(XMLNode.attribute(withName: qualified, uri: ns, stringValue: value) as! XMLNode)
    }

    /// The name with the prefix the namespace already has there, declaring
    /// it if it has none.
    static func qualifiedName(_ name: String, prefix: String, ns: String, on element: XMLElement) -> String {
        if let existing = element.resolvePrefix(forNamespaceURI: ns), !existing.isEmpty { return existing + ":" + name }
        element.addNamespace(XMLNode.namespace(withName: prefix, stringValue: ns) as! XMLNode)
        return prefix + ":" + name
    }

    /// A child element of the first description holding text, for long
    /// values that read better on lines of their own than in an attribute.
    static func setElement(_ name: String, prefix: String, ns: String, to text: String, in descriptions: [XMLElement]) {
        set(name, prefix: prefix, ns: ns, to: nil, in: descriptions)
        guard let first = descriptions.first else { return }
        let property = XMLElement(name: qualifiedName(name, prefix: prefix, ns: ns, on: first), uri: ns)
        property.stringValue = text
        appendIndented(property, to: first)
    }

    static func appendIndented(_ property: XMLElement, to first: XMLElement) {
        func text(_ s: String) -> XMLNode { XMLNode.text(withStringValue: s) as! XMLNode }
        if let last = first.children?.last, last.kind == .text { last.stringValue = "\n   " }
        else { first.addChild(text("\n   ")) }
        first.addChild(property)
        first.addChild(text("\n  "))
    }

    /// An ordered list (rdf:Seq) as a child element of the first
    /// description, indented as Adobe writes it: darktable walks the list
    /// expecting the whitespace between elements.
    static func setList(_ name: String, prefix: String, ns: String, to items: [String], in descriptions: [XMLElement]) {
        set(name, prefix: prefix, ns: ns, to: nil, in: descriptions)
        guard let first = descriptions.first else { return }
        let rdf = first.resolvePrefix(forNamespaceURI: rdfNS).flatMap { $0.isEmpty ? nil : $0 } ?? "rdf"
        func text(_ s: String) -> XMLNode { XMLNode.text(withStringValue: s) as! XMLNode }
        let property = XMLElement(name: qualifiedName(name, prefix: prefix, ns: ns, on: first), uri: ns)
        let seq = XMLElement(name: rdf + ":Seq", uri: rdfNS)
        for item in items {
            seq.addChild(text("\n     "))
            let li = XMLElement(name: rdf + ":li", uri: rdfNS)
            li.stringValue = item
            seq.addChild(li)
        }
        seq.addChild(text("\n    "))
        property.addChild(text("\n    "))
        property.addChild(seq)
        property.addChild(text("\n   "))
        appendIndented(property, to: first)
    }

    static let emptyPacket = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="cross-process">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""/>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
}
