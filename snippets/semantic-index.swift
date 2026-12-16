// What: The on-device semantic index behind "similar content" and the
//       sources that "Ask Atrium" cites.
// Why:  Search has to work offline, in German and English, without sending
//       the vault anywhere. The index is derived data: it lives outside the
//       vault, does not sync, and can be rebuilt from the Markdown at any time.
// Excerpt, trimmed for reading. Comments translated from German.

/// Note: mean pooling over NLContextualEmbedding was tested and rejected.
/// Its scores are strongly anisotropic (unrelated texts score ~0.9) and the
/// ranking was unreliable. The per-language sentence embeddings separate cleanly.
actor SemanticIndexStore {
    static let shared = SemanticIndexStore()

    /// Calibrated with a smoke test: relevant hits score ~0.4–0.55,
    /// unrelated ones below ~0.35.
    private static let minScore: Float = 0.32
    private static let relativeWindow: Float = 0.08

    /// Sentence embedding model per language (nil = not available on this device).
    private var models: [String: NLEmbedding?] = [:]
    private var entries: [String: SemanticFileEntry] = [:]

    // MARK: Refresh

    /// Incremental: only files whose content hash changed are embedded again,
    /// files that disappeared are removed.
    func refresh(with snapshots: [VaultFileSnapshot]) async {
        loadStoreIfNeeded()
        // Without a model, hash nothing. Otherwise files would be marked
        // "current" and never embedded once the model becomes available.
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
            await Task.yield()   // let search requests in between
        }
        if dirty { persist() }
    }

    // MARK: Search

    /// Best chunk per file, by cosine similarity. The query is embedded once
    /// per language and each chunk is compared with the query vector of its
    /// own language. Weak hits drop out by an absolute and a relative threshold.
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

    // MARK: Model

    private func model(for lang: String) -> NLEmbedding? {
        if let cached = models[lang] { return cached }
        let model = NLEmbedding.sentenceEmbedding(for: lang == "en" ? .english : .german)
        models[lang] = model
        return model
    }

    /// L2-normalised, so the dot product of two vectors is their cosine similarity.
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

    /// Paragraph chunks of ~300–1200 characters, so each fits the model's
    /// context and hits stay locatable at paragraph level.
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
}
