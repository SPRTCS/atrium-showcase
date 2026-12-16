// What: How a model's answer turns into vault edits: a closed set of
//       operations, a review gate, and a validator that applies them.
// Why:  The model never writes files. It proposes typed operations. Atrium
//       decides whether to ask the user first, rejects anything outside the
//       set, keeps the user's own choices, and records the rest as one
//       changeset (see changeset-rollback.swift).
// Excerpt, trimmed for reading. Comments translated from German.

// MARK: - The only operations a model may propose

struct AIOperation: Codable, Sendable {
    static let allowedTypes: Set<String> = [
        "append_fact", "update_project_status", "create_decision", "update_decision",
        "create_task", "update_task", "complete_task", "create_person_note", "flag_conflict",
        "merge_duplicate", "update_context_pack", "append_source_reference",
    ]
    // Used by the review sheet: two types are review-only and never applied.
    var canApply: Bool { Self.allowedTypes.contains(type) && !["merge_duplicate", "update_context_pack"].contains(type) }
}

enum TrustMode: String, Codable, CaseIterable, Sendable {
    case autoApply   // "Tidy up yourself, ask when unsure"
    case review      // "Always ask first"

    /// Below this assignment confidence Atrium asks even in auto mode.
    static let autoApplyMinimumConfidence = 0.6
}

// MARK: - The review gate (ProcessingService)

let result = try await AIService.extract(content: content, capture: capture,
                                         areas: areas, projects: projects)

// Notes written by agents can always go to review, independent of the user's mode.
let agentNeedsReview = capture.sourceApp == "MCP-Agent"
    && VaultPreferences.load(root: VaultManager.shared.root).agentCapturesNeedReview == true
// "Tidy up yourself" only covers confident assignments.
let uncertain = (result.classification?.confidence ?? 1) < TrustMode.autoApplyMinimumConfidence
if AppSettings.shared.trustMode == .review || agentNeedsReview || uncertain {
    context.insert(PendingAIResult(captureId: capture.id, resultJSON: result.encodedJSON()))
    capture.status = .needsReview
} else {
    try VaultApplier.apply(result: result, capture: capture, context: context)
}

// MARK: - The validator (VaultApplier)

/// A manual choice by the user always wins over the model's classification.
static func resolveTargets(result: ExtractionResult, capture: CaptureItem,
                           knownAreas: Set<String>, knownProjects: Set<String>) -> Resolution {
    var res = Resolution()
    if let userArea = capture.userSelectedArea {
        res.area = userArea
    } else if let aiArea = result.classification?.areas?.first(where: { knownAreas.contains($0) }) {
        res.area = aiArea
    }
    // ... same for the project
    if res.area == nil && res.project == nil {
        res.needsReview = true
        res.notes.append("No safe assignment to an area or project. Please check.")
    }
    return res
}

func appendLine(_ line: String, file: String, section: String, dir: URL) throws {
    let url = dir.appendingPathComponent(file)
    guard vault.contains(url) else { return }  // never outside the vault
    var doc = MarkdownDoc.parse(vault.read(url) ?? "")
    doc.body = MarkdownDoc.appending(line: line, toSection: section, in: doc.body)
    doc.set("updated_at", VaultManager.isoNow())
    try builder.write(doc.serialized(), to: url)
}

for op in result.proposed_operations ?? [] {
    guard AIOperation.allowedTypes.contains(op.type) else {
        rejectedOps.append(op.type)
        continue
    }
    guard let dir = targetContextDir(op.target) else {
        rejectedOps.append("\(op.type) (no valid target)")
        continue
    }
    switch op.type {
    case "append_fact":
        guard let text = op.text ?? op.title else { continue }
        try appendLine("- [\(stamp)] \(text) — Source: \(sourceRef)",
                       file: "context.md", section: "Wichtige Fakten", dir: dir)
    case "create_decision", "update_decision":
        guard let title = op.title ?? op.text else { continue }
        // Skips near-duplicates; marks an older similar decision as superseded.
        try applyDecision(title: title, rationale: op.rationale, dir: dir,
                          tags: op.tags?.values ?? [], supersedes: op.supersedes)
    case "create_task":
        guard let title = op.title ?? op.text else { continue }
        try createTask(title: title, notes: op.title != nil ? op.text : nil, priority: op.priority, dir: dir)
    case "flag_conflict":
        // Contradictions become an explicit conflict the user resolves, never an overwrite.
        try recordConflict(detail: op.text ?? op.title ?? "Unnamed conflict", suggestion: op.rationale,
                           area: resolution.area, project: resolution.project,
                           captureId: capture.id, builder: builder, context: context)
    case "merge_duplicate", "update_context_pack":
        rejectedOps.append("\(op.type) (review only)")
    // ... update_project_status, update_task, complete_task, create_person_note, append_source_reference
    default:
        rejectedOps.append(op.type)
    }
}
