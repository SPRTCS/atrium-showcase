// MARK: - Index-Actor

/// Semantischer Suchindex auf Basis von Apples on-device Sentence-Embeddings
/// (NLEmbedding, pro Sprache — Deutsch und Englisch). Der Index ist wie der
/// SwiftData-Index abgeleitet und rekonstruierbar (Plan §1.1) — er liegt bewusst
/// lokal im Application Support und nicht im Vault, damit er nicht über
/// iCloud Drive synchronisiert wird (geräte-spezifisch, binär).
///
/// Hinweis: Mean-Pooling über NLContextualEmbedding wurde getestet und
/// verworfen — die Scores sind stark anisotrop (unverwandte Texte ~0.9) und
/// das Ranking unzuverlässig. Die Sentence-Embeddings trennen sauber.
actor SemanticIndexStore {
    static let shared = SemanticIndexStore()

    /// Kalibriert per Smoke-Test: relevante Treffer liegen ~0.4–0.55,
    /// irrelevante unter ~0.35.
    private static let minScore: Float = 0.32
    private static let relativeWindow: Float = 0.08

    /// Sentence-Embedding-Modelle pro Sprache (nil = auf diesem Gerät nicht verfügbar)
    private var models: [String: NLEmbedding?] = [:]

    private var entries: [String: SemanticFileEntry] = [:]
    private var storeLoaded = false

    private let storeURL: URL

    /// Eigener Speicherort nur für Tests — die App nutzt `shared`.
    init(storeURL: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Atrium/semantic-index-v1.plist")) {
        self.storeURL = storeURL
    }

    // MARK: Aktualisieren

    /// Inkrementeller Refresh: nur Dateien mit geändertem Inhalts-Hash werden
    /// neu eingebettet, verschwundene Dateien werden ausgetragen.
    func refresh(with snapshots: [VaultFileSnapshot]) async {
        loadStoreIfNeeded()
        // Ohne verfügbares Modell nichts hashen — sonst würden Dateien als
        // "aktuell" markiert und nach Modell-Verfügbarkeit nie eingebettet.
        guard model(for: "de") != nil || model(for: "en") != nil else { return }

        var dirty = false
        let liveRels = Set(snapshots.map(\.relPath))
        for rel in entries.keys where !liveRels.contains(rel) {
            entries.removeValue(forKey: rel)
            dirty = true
        }

        for snapshot in snapshots {
            let hash = Self.hash(of: snapshot.body)
            if entries[snapshot.relPath]?.contentHash == hash { continue }
            let chunks = Self.chunk(snapshot.body).compactMap { text -> SemanticChunk? in
                let lang = Self.dominantLanguage(of: text)
                guard let vec = vector(for: text, lang: lang) else { return nil }
                return SemanticChunk(snippet: Self.snippet(of: text), lang: lang, vector: vec)
            }
            entries[snapshot.relPath] = SemanticFileEntry(contentHash: hash, chunks: chunks)
            dirty = true
            // Actor zwischendurch für Suchanfragen freigeben
            await Task.yield()
        }

        if dirty { persist() }
    }

    // MARK: Suchen

    /// Bester Chunk pro Datei, absteigend nach Cosine-Ähnlichkeit. Die Query
    /// wird pro Sprache eingebettet und jeder Chunk gegen den Query-Vektor
    /// seiner eigenen Sprache verglichen. Schwache Treffer fallen über eine
    /// absolute und eine relative Schwelle (Abstand zum Top-Treffer) heraus.
    func search(_ query: String, limit: Int = 10) async -> [SemanticHit] {
        loadStoreIfNeeded()
        guard !entries.isEmpty else { return [] }

        var queryVectors: [String: [Float]] = [:]
        for lang in ["de", "en"] {
            if let vec = vector(for: query, lang: lang) { queryVectors[lang] = vec }
        }
        guard !queryVectors.isEmpty else { return [] }

        var bestPerFile: [String: SemanticHit] = [:]
        for (rel, entry) in entries {
            for chunk in entry.chunks {
                guard let queryVector = queryVectors[chunk.lang] else { continue }
                let score = Self.dot(queryVector, chunk.vector)
                if let existing = bestPerFile[rel], existing.score >= score { continue }
                bestPerFile[rel] = SemanticHit(relPath: rel, snippet: chunk.snippet, score: score)
            }
        }
        let ranked = bestPerFile.values.sorted { $0.score > $1.score }
        guard let top = ranked.first?.score, top >= Self.minScore else { return [] }
        return ranked.prefix(limit).filter { $0.score >= max(Self.minScore, top - Self.relativeWindow) }
    }

    // MARK: Modell

    private func model(for lang: String) -> NLEmbedding? {
        if let cached = models[lang] { return cached }
        let nlLanguage: NLLanguage = lang == "en" ? .english : .german
        let model = NLEmbedding.sentenceEmbedding(for: nlLanguage)
        models[lang] = model
        return model
    }

    /// L2-normalisierter Satz-Vektor — damit ist das Skalarprodukt zweier
    /// Vektoren ihre Cosine-Ähnlichkeit.
    private func vector(for text: String, lang: String) -> [Float]? {
        guard let model = model(for: lang), let raw = model.vector(for: text) else { return nil }
        let norm = raw.reduce(0.0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return nil }
        return raw.map { Float($0 / norm) }
    }

    private nonisolated static func dominantLanguage(of text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.german, .english]
        recognizer.processString(String(text.prefix(400)))
        return recognizer.dominantLanguage == .english ? "en" : "de"
    }

    // MARK: Persistenz

    private func loadStoreIfNeeded() {
        guard !storeLoaded else { return }
        storeLoaded = true
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? PropertyListDecoder().decode([String: SemanticFileEntry].self, from: data)
        else { return }
        entries = decoded
    }

    private func persist() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: .atomic)
    }

    // MARK: Helfer

    private nonisolated static func hash(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Teilt einen Markdown-Body in Absatz-Chunks (~300–1200 Zeichen), damit
    /// jeder Chunk in das Kontextfenster des Embedding-Modells passt und
    /// Treffer auf Absatz-Ebene lokalisierbar bleiben.
    private nonisolated static func chunk(_ body: String, maxChunks: Int = 60) -> [String] {
        var chunks: [String] = []
        var current = ""
        for paragraph in body.components(separatedBy: "\n\n") {
            let part = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            current += current.isEmpty ? part : "\n\n" + part
            if current.count >= 300 {
                chunks.append(String(current.prefix(1200)))
                current = ""
                if chunks.count >= maxChunks { return chunks }
            }
        }
        if !current.isEmpty { chunks.append(String(current.prefix(1200))) }
        return chunks
    }

    private nonisolated static func snippet(of chunk: String) -> String {
        let line = chunk.components(separatedBy: "\n")
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? chunk
        return String(line.trimmingCharacters(in: .whitespaces).prefix(120))
    }

    private nonisolated static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var result: Float = 0
        for i in 0..<min(a.count, b.count) { result += a[i] * b[i] }
        return result
    }
}

