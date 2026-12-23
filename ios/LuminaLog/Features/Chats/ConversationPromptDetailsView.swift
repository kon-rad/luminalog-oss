import SwiftUI

struct ConversationPromptDetailsView: View {
    private let replies: [ChatMessage]
    @State private var expanded: Set<String> = []

    init(messages: [ChatMessage]) {
        replies = messages.filter { $0.role == .assistant }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.s) {
                if replies.isEmpty {
                    Text("Prompt details appear after a reply.")
                        .font(.uiBody).foregroundStyle(Color.textSecondary)
                }
                ForEach(Array(replies.enumerated()), id: \.element.id) { index, reply in
                    ThemedSection {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expanded.contains(reply.id) },
                            set: { open in
                                if open { expanded.insert(reply.id) } else { expanded.remove(reply.id) }
                            }
                        )) {
                            turnDetails(reply)
                        } label: {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                HStack {
                                    Text("Reply \(index + 1)").font(.uiBody.weight(.semibold))
                                    Spacer()
                                    Text(reply.createdAt, style: .time).font(.captionText)
                                }
                                Text(verbatim: reply.text).lineLimit(1)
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
        .onChange(of: replies.first?.id, initial: true) { _, id in
            if let id { expanded = [id] }
        }
    }

    @ViewBuilder
    private func turnDetails(_ reply: ChatMessage) -> some View {
        if let details = reply.promptDetails {
            expandable("System prompt", details.systemPrompt)
            ForEach(Array(details.context.enumerated()), id: \.offset) { _, item in
                expandable(item.title, item.content)
            }
            ForEach(Array((details.toolCalls ?? []).enumerated()), id: \.offset) { _, call in
                DisclosureGroup(call.name) {
                    section("Query", call.query)
                    section("Result", call.result)
                }
            }
            ForEach(Array(details.messages.enumerated()), id: \.offset) { _, item in
                input(item, role: item.role == "user" ? "You" : item.role == "assistant" ? "Argo" : item.role)
            }
        } else {
            Text(reply.promptDetailsExceededStorageLimit == true
                 ? "This prompt exceeded the storage limit for a saved message."
                 : "No prompt details were recorded for this reply.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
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
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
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
