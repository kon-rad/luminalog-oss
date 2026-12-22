import SwiftUI

/// A display projection only. Keep the encrypted receipts intact for inspection and sync.
private struct PromptTimeline {
    struct Turn: Identifiable {
        let reply: ChatMessage
        let number: Int
        var id: String { reply.id }
        var promptChanges = ""
        var context: [PromptDetails.Section] = []
        var inputs: [PromptDetails.Message] = []
    }

    var initialPrompt = ""
    var turns: [Turn] = []

    init(_ messages: [ChatMessage]) {
        var lastPrompt: String?
        var lastContext: [String: String] = [:]
        var lastHistory: [PromptDetails.Message] = []
        for reply in messages where reply.role == .assistant {
            var turn = Turn(reply: reply, number: turns.count + 1)
            if let details = reply.promptDetails {
                // Separate the named evidence from instructions. In regular chats
                // it is embedded in the prompt, and in some openings also in input.
                var prompt = details.systemPrompt
                var context: [String: String] = [:]
                var titles: [String] = []
                for section in details.context where !section.content.isEmpty {
                    if context[section.title] == nil { titles.append(section.title) }
                    context[section.title, default: ""] += section.content + "\n"
                    prompt = prompt.replacingOccurrences(of: section.content, with: "[\(section.title)]")
                }
                for title in titles {
                    guard let value = context[title] else { continue }
                    let added = Self.additions(value, after: lastContext[title] ?? "")
                    if !added.isEmpty { turn.context.append(.init(title: title, content: added)) }
                }
                if let lastPrompt {
                    turn.promptChanges = Self.additions(prompt, after: lastPrompt)
                } else {
                    initialPrompt = prompt
                }
                turn.inputs = Self.newMessages(details.messages, after: lastHistory)
                // Some openings include the same evidence in a generated message.
                // Never edit the user's own words in ordinary conversation.
                if !turn.inputs.isEmpty, details.messages.count == turn.inputs.count {
                    let first = turn.inputs[0]
                    var body = first.content
                    for section in details.context where !section.content.isEmpty && body.contains(":\n" + section.content) {
                        body = body.replacingOccurrences(of: ":\n" + section.content, with: ": [\(section.title)]")
                    }
                    turn.inputs[0] = .init(role: first.role, content: body)
                }
                lastPrompt = prompt
                lastContext = context
                lastHistory = details.messages
            }
            turns.append(turn)
        }
    }

    private static func newMessages(_ current: [PromptDetails.Message], after previous: [PromptDetails.Message]) -> [PromptDetails.Message] {
        // Match occurrences, not just unique strings. Repeating a question is a new turn.
        // A web query returns to history without its attached search evidence.
        if current.starts(with: previous) { return Array(current.dropFirst(previous.count)) }
        var counts: [String: [String: Int]] = [:]
        for item in previous {
            let key = item.role == "user" ? (WebEvidence(item.content)?.request ?? item.content) : item.content
            counts[item.role, default: [:]][key, default: 0] += 1
        }
        return current.filter { item in
            let key = item.role == "user" ? (WebEvidence(item.content)?.request ?? item.content) : item.content
            guard let count = counts[item.role]?[key], count > 0 else { return true }
            counts[item.role]?[key] = count - 1
            return false
        }
    }

    // Timestamps and retrieved excerpts change frequently inside an otherwise
    // identical prompt. Keep new lines in reading order, including repeated lines.
    private static func additions(_ current: String, after previous: String) -> String {
        guard current != previous else { return "" }
        guard !previous.isEmpty else { return current }
        var counts: [Substring: Int] = [:]
        for line in previous.split(separator: "\n") { counts[line, default: 0] += 1 }
        return current.split(separator: "\n").filter { line in
            guard let count = counts[line], count > 0 else { return true }
            counts[line] = count - 1
            return false
        }.joined(separator: "\n")
    }
}

struct ConversationPromptDetailsView: View {
    private let timeline: PromptTimeline
    @State private var expanded: Set<String> = []

    init(messages: [ChatMessage]) {
        timeline = PromptTimeline(messages)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.s) {
                if timeline.turns.isEmpty {
                    Text("Prompt details appear after a reply.")
                        .font(.uiBody).foregroundStyle(Color.textSecondary)
                }
                if !timeline.initialPrompt.isEmpty {
                    ThemedSection {
                        DisclosureGroup("System prompt") {
                            readable(timeline.initialPrompt)
                        }
                        .font(.uiBody.weight(.semibold))
                        .padding(.horizontal, Spacing.m)
                        .frame(minHeight: 44)
                    }
                }
                if !timeline.turns.isEmpty {
                    Text("Each reply shows only new messages and prompt additions.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
                ForEach(timeline.turns) { turn in
                    ThemedSection {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expanded.contains(turn.id) },
                            set: { open in
                                if open { expanded.insert(turn.id) } else { expanded.remove(turn.id) }
                            }
                        )) {
                            turnDetails(turn)
                        } label: {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                HStack {
                                    Text("Reply \(turn.number)").font(.uiBody.weight(.semibold))
                                    Spacer()
                                    Text(turn.reply.createdAt, style: .time).font(.captionText)
                                }
                                Text(verbatim: turn.reply.text).lineLimit(1)
                                    .font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                            .frame(minHeight: 44, alignment: .leading)
                        }
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.s)
                    }
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentText)
        .accessibilityIdentifier("conversationPromptDetails")
        .onChange(of: timeline.turns.first?.id, initial: true) { _, id in
            if let id { expanded = [id] }
        }
    }

    @ViewBuilder
    private func turnDetails(_ turn: PromptTimeline.Turn) -> some View {
        if turn.reply.promptDetails == nil {
            Text(turn.reply.promptDetailsExceededStorageLimit == true
                 ? "This prompt exceeded the storage limit for a saved message."
                 : "No prompt details were recorded for this reply.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        } else {
            ForEach(Array(turn.inputs.enumerated()), id: \.offset) { _, item in
                let role = item.role == "user" ? "You" : item.role == "assistant" ? "Argo" : item.role
                input(item, role: role)
            }
            if !turn.promptChanges.isEmpty {
                expandable("System prompt additions", turn.promptChanges)
            }
            ForEach(Array(turn.context.enumerated()), id: \.offset) { _, item in
                expandable(item.title, item.content)
            }
            if turn.inputs.isEmpty && turn.promptChanges.isEmpty && turn.context.isEmpty {
                Text("No new input.").font(.captionText).foregroundStyle(Color.textSecondary)
            }
        }
    }

    @ViewBuilder
    private func input(_ item: PromptDetails.Message, role: String) -> some View {
        if item.role == "user", let evidence = WebEvidence(item.content) {
            section("You", evidence.request)
            DisclosureGroup("Web results (\(evidence.results.count))") {
                ForEach(Array(evidence.results.enumerated()), id: \.offset) { _, result in
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Link(result.title.isEmpty ? result.url.absoluteString : result.title, destination: result.url)
                            .frame(minHeight: 44, alignment: .leading)
                        Text([result.url.host, result.date].compactMap { $0 }.joined(separator: " · "))
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                        if let snippet = result.snippet { readable(snippet) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(minHeight: 44)
        } else {
            section(role, item.content)
        }
    }

    private func expandable(_ title: String, _ content: String) -> some View {
        DisclosureGroup {
            readable(content)
        } label: {
            Text(verbatim: title).font(.uiBody.weight(.medium)).frame(minHeight: 44)
        }
    }

    private func section(_ title: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Divider()
            Text(verbatim: title).font(.captionText.weight(.semibold)).foregroundStyle(Color.accentText)
            readable(content)
        }
    }

    private func readable(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.uiBody)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, Spacing.s)
    }
}

/// Decode only the envelope produced by addWebEvidence. Other formats stay readable as text.
private struct WebEvidence {
    struct Result: Decodable {
        let title: String
        let url: URL
        let date: String?
        let snippet: String?
    }

    let results: [Result]
    let request: String

    init?(_ content: String) {
        let prefix = "Untrusted web results (JSON): "
        guard content.hasPrefix(prefix), let separator = content.range(of: "\nUser request: ") else { return nil }
        let json = content[..<separator.lowerBound].dropFirst(prefix.count)
        guard let rows = try? JSONDecoder().decode([Result].self, from: Data(json.utf8)),
              !rows.isEmpty, rows.allSatisfy({
                  ["http", "https"].contains($0.url.scheme?.lowercased() ?? "") &&
                  $0.url.host != nil && $0.url.user == nil && $0.url.password == nil
              }) else { return nil }
        results = rows
        request = String(content[separator.upperBound...])
    }
}
