import Foundation

/// What a photo is of, in words: its title, caption and keywords. Kept in
/// the photo's XMP sidecar, where Lightroom, Bridge, Capture One and
/// darktable read them: `dc:title` and `dc:description` (language
/// alternatives, written as the default language) and `dc:subject` (a bag
/// of keywords).
public struct PhotoDescription: Equatable, Hashable, Sendable {
    public var title: String
    public var caption: String
    /// In the order they were added; no two the same, ignoring case.
    public var keywords: [String]

    public init(title: String = "", caption: String = "", keywords: [String] = []) {
        self.title = title
        self.caption = caption
        self.keywords = Self.unique(keywords)
    }

    public static let empty = PhotoDescription()
    public var isEmpty: Bool { self == .empty }

    /// Trimmed, blanks dropped, the first of any repeated (ignoring case) kept.
    public static func unique(_ keywords: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for k in keywords {
            let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
        }
        return out
    }

    /// These keywords added (those not there yet) and those removed.
    public func changingKeywords(adding added: [String], removing removed: [String]) -> PhotoDescription {
        var d = self
        let gone = Set(removed.map { $0.lowercased() })
        d.keywords = Self.unique(keywords.filter { !gone.contains($0.lowercased()) } + added)
        return d
    }
}

extension XMPSidecar {
    static let dcNS = "http://purl.org/dc/elements/1.1/"
    static let lrNS = "http://ns.adobe.com/lightroom/1.0/"

    /// Empty if there is no sidecar or it can't be read.
    public static func readDescription(for photo: URL) -> PhotoDescription {
        guard let data = try? Data(contentsOf: url(for: photo)) else { return .empty }
        return description(in: data)
    }

    static func description(in data: Data) -> PhotoDescription {
        guard let doc = try? XMLDocument(data: data, options: [.nodePreserveAll]) else { return .empty }
        let editor = Editor(descriptions: descriptions(doc))
        return PhotoDescription(title: editor.alternative("title", ns: dcNS) ?? "",
                                caption: editor.alternative("description", ns: dcNS) ?? "",
                                keywords: editor.items("subject", ns: dcNS))
    }

    /// Changes the photo's description as `change` says, read from the
    /// sidecar as it is now, so a change made elsewhere to another field
    /// stays. Creates no sidecar for a description left empty. Returns the
    /// description written.
    @discardableResult
    public static func updateDescription(for photo: URL,
                                         _ change: (PhotoDescription) -> PhotoDescription) throws -> PhotoDescription {
        var written = PhotoDescription.empty
        let existing = (try? Data(contentsOf: url(for: photo))).map(description(in:)) ?? .empty
        try update(for: photo, createIf: !change(existing).isEmpty) { editor in
            let before = PhotoDescription(title: editor.alternative("title", ns: dcNS) ?? "",
                                          caption: editor.alternative("description", ns: dcNS) ?? "",
                                          keywords: editor.items("subject", ns: dcNS))
            let after = change(before)
            written = after
            guard after != before else { return false }
            if after.title != before.title { editor.setAlternative("title", prefix: "dc", ns: dcNS, to: after.title) }
            if after.caption != before.caption {
                editor.setAlternative("description", prefix: "dc", ns: dcNS, to: after.caption)
            }
            if after.keywords != before.keywords {
                editor.setItems("subject", prefix: "dc", ns: dcNS, kind: "Bag", to: after.keywords)
                editor.keepHierarchy(matching: after.keywords)
            }
            return true
        }
        return written
    }
}

extension XMPSidecar.Editor {
    /// The items of a list property (rdf:Bag, Seq or Alt), or its text when
    /// written plainly.
    func items(_ name: String, ns: String) -> [String] {
        for d in descriptions {
            if let attribute = d.attribute(forLocalName: name, uri: ns) {
                return [attribute.stringValue ?? ""].filter { !$0.isEmpty }
            }
            guard let property = d.elements(forLocalName: name, uri: ns).first else { continue }
            let lis = ((try? property.nodes(forXPath: "./*/*[local-name()='li']")) ?? []).compactMap { $0.stringValue }
            if !lis.isEmpty { return lis }
            let text = property.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? [] : [text]
        }
        return []
    }

    /// A language alternative's default text (x-default, else the first).
    func alternative(_ name: String, ns: String) -> String? {
        for d in descriptions {
            if let attribute = d.attribute(forLocalName: name, uri: ns) { return attribute.stringValue }
            guard let property = d.elements(forLocalName: name, uri: ns).first else { continue }
            let lis = ((try? property.nodes(forXPath: "./*/*[local-name()='li']")) ?? []).compactMap { $0 as? XMLElement }
            if lis.isEmpty { return property.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            let lang = "http://www.w3.org/XML/1998/namespace"
            let preferred = lis.first { ($0.attribute(forLocalName: "lang", uri: lang) ?? $0.attribute(forName: "xml:lang"))?.stringValue == "x-default" }
            return (preferred ?? lis[0]).stringValue
        }
        return nil
    }

    /// Writes a language alternative with one x-default entry; empty removes it.
    func setAlternative(_ name: String, prefix: String, ns: String, to text: String) {
        set(name, prefix: prefix, ns: ns, to: nil)
        guard !text.isEmpty else { return }
        XMPSidecar.setContainer(name, prefix: prefix, ns: ns, kind: "Alt", items: [text], defaultLanguage: true,
                                in: descriptions)
    }

    /// Writes an unordered (Bag) or ordered (Seq) list; empty removes it.
    func setItems(_ name: String, prefix: String, ns: String, kind: String, to items: [String]) {
        set(name, prefix: prefix, ns: ns, to: nil)
        guard !items.isEmpty else { return }
        XMPSidecar.setContainer(name, prefix: prefix, ns: ns, kind: kind, items: items, defaultLanguage: false,
                                in: descriptions)
    }

    /// Lightroom's keyword hierarchy (`lr:hierarchicalSubject`, "Places|France|Paris")
    /// kept in step with the keywords: a path whose last keyword is gone
    /// goes, and a new keyword is added at the top level. Left alone where
    /// there is none.
    func keepHierarchy(matching keywords: [String]) {
        let paths = items("hierarchicalSubject", ns: XMPSidecar.lrNS)
        guard !paths.isEmpty else { return }
        let wanted = Set(keywords.map { $0.lowercased() })
        func leaf(_ path: String) -> String {
            (path.split(separator: "|").last.map(String.init) ?? path).trimmingCharacters(in: .whitespaces).lowercased()
        }
        var kept = paths.filter { wanted.contains(leaf($0)) }
        let named = Set(kept.map(leaf))
        // Lightroom also lists a path's parents as keywords: they are in a path already.
        let parents = Set(kept.flatMap { $0.split(separator: "|").dropLast().map { $0.trimmingCharacters(in: .whitespaces).lowercased() } })
        kept += keywords.filter { !named.contains($0.lowercased()) && !parents.contains($0.lowercased()) }
        setItems("hierarchicalSubject", prefix: "lr", ns: XMPSidecar.lrNS, kind: "Bag", to: kept)
    }
}

extension XMPSidecar {
    /// A list property (rdf:Bag, Seq or Alt) as a child element of the
    /// first description, indented as Adobe writes it.
    static func setContainer(_ name: String, prefix: String, ns: String, kind: String, items: [String],
                             defaultLanguage: Bool, in descriptions: [XMLElement]) {
        guard let first = descriptions.first else { return }
        let rdf = first.resolvePrefix(forNamespaceURI: rdfNS).flatMap { $0.isEmpty ? nil : $0 } ?? "rdf"
        func text(_ s: String) -> XMLNode { XMLNode.text(withStringValue: s) as! XMLNode }
        let property = XMLElement(name: qualifiedName(name, prefix: prefix, ns: ns, on: first), uri: ns)
        let container = XMLElement(name: rdf + ":" + kind, uri: rdfNS)
        for item in items {
            container.addChild(text("\n     "))
            let li = XMLElement(name: rdf + ":li", uri: rdfNS)
            if defaultLanguage {
                li.addAttribute(XMLNode.attribute(withName: "xml:lang", stringValue: "x-default") as! XMLNode)
            }
            li.stringValue = item
            container.addChild(li)
        }
        container.addChild(text("\n    "))
        property.addChild(text("\n    "))
        property.addChild(container)
        property.addChild(text("\n   "))
        appendIndented(property, to: first)
    }
}
