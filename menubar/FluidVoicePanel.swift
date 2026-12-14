import AppKit
import SwiftUI

struct FluidVoicePanel: View {
    @ObservedObject var store: FluidVoiceStore
    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var original = false

    var body: some View {
        // Filter once per render; every row reads the selection.
        let matches = store.filtered(search: search)
        let selected = matches.first(where: { $0.id == selectedID }) ?? matches.first
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(PanelStyle.muted)
                    TextField("Search dictations", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }.help("Clear search")
                    }
                }.padding(10).background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                Button {
                    store.refresh(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Refresh FluidVoice history").disabled(store.loading)
                Button("Open FluidVoice") { openFluidVoice() }.font(.system(size: 11))
            }.buttonStyle(.plain)
            HStack {
                Text("\(store.entries.count) saved dictations").fontWeight(.medium)
                Spacer()
                if store.loading && store.entries.isEmpty { ProgressView().controlSize(.small) }
                Text("From FluidVoice on this Mac").foregroundStyle(PanelStyle.muted)
            }.font(.system(size: 11))
            if let error = store.error {
                empty(title: "History unavailable", message: error)
            } else if matches.isEmpty {
                empty(
                    title: search.isEmpty ? "Your spoken words, ready to reuse" : "No matching dictations",
                    message: search.isEmpty
                        ? "Dictate with FluidVoice. Saved transcriptions will appear here with a Copy button."
                        : "Try another word or clear the search.")
            } else {
                GeometryReader { geometry in
                    HStack(spacing: 12) {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(matches) { entry in
                                    Button {
                                        selectedID = entry.id; original = false
                                    } label: {
                                        VStack(alignment: .leading, spacing: 7) {
                                            HStack {
                                                Text(entry.timestamp, style: .date)
                                                Spacer(minLength: 2)
                                                Text(entry.timestamp, style: .time)
                                            }.font(.system(size: 9)).foregroundStyle(PanelStyle.muted)
                                            Text(entry.text).font(.system(size: 12)).lineLimit(3)
                                                .multilineTextAlignment(.leading).frame(
                                                    maxWidth: .infinity, alignment: .leading)
                                            HStack {
                                                Text(entry.appName.isEmpty ? "Dictation" : entry.appName).lineLimit(1)
                                                Spacer()
                                                if entry.wasAIProcessed {
                                                    Image(systemName: "sparkles").accessibilityLabel("Enhanced text")
                                                }
                                            }.font(.system(size: 9)).foregroundStyle(PanelStyle.muted)
                                        }.padding(12).background(
                                            selected?.id == entry.id ? Color.white.opacity(0.12) : PanelStyle.card,
                                            in: RoundedRectangle(cornerRadius: 10)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10).stroke(
                                                selected?.id == entry.id
                                                    ? PanelStyle.accent.opacity(0.5) : Color.white.opacity(0.06)))
                                    }.buttonStyle(.plain).contextMenu { Button("Copy text") { store.copy(entry) } }
                                }
                            }
                        }.frame(width: max(165, min(230, geometry.size.width * 0.32)))
                        if let entry = selected {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.id == store.entries.first?.id ? "Latest dictation" : "Dictation")
                                            .font(.system(size: 14, weight: .semibold))
                                        Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened)).font(
                                            .system(size: 10)
                                        ).foregroundStyle(PanelStyle.muted)
                                    }
                                    Spacer(minLength: 4)
                                    Button {
                                        store.copy(entry, original: original)
                                    } label: {
                                        Label(
                                            store.copiedID == entry.id ? "Copied" : "Copy",
                                            systemImage: store.copiedID == entry.id ? "checkmark" : "doc.on.doc"
                                        )
                                        .font(.system(size: 12, weight: .semibold)).padding(.horizontal, 12).padding(
                                            .vertical, 8
                                        )
                                        .foregroundStyle(.black).background(
                                            PanelStyle.accent, in: RoundedRectangle(cornerRadius: 8))
                                    }.buttonStyle(.plain)
                                        .keyboardShortcut("c", modifiers: [.command, .shift]).help(
                                            "Copy displayed text (Shift-Command-C)")
                                }
                                if entry.rawText != entry.text && !entry.rawText.isEmpty {
                                    Picker("Text version", selection: $original) {
                                        Text("Final text").tag(false)
                                        Text("Original speech").tag(true)
                                    }.pickerStyle(.segmented).labelsHidden()
                                }
                                ScrollView {
                                    Text(original ? entry.rawText : entry.text).font(.system(size: 14)).lineSpacing(6)
                                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading)
                                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                Text("Copy, then paste anywhere with ⌘V.").font(.system(size: 10)).foregroundStyle(
                                    PanelStyle.muted)
                            }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
            Text(
                store.skipped > 0
                    ? "\(store.skipped) unreadable entries skipped. History is managed in FluidVoice."
                    : "History stays in FluidVoice. This tab reads it locally and refreshes while open."
            )
            .font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
        }.onChange(of: selected?.id) { _ in original = false }
    }
    private func empty(title: String, message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform").font(.system(size: 34)).foregroundStyle(PanelStyle.accent)
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(message).font(.system(size: 12)).foregroundStyle(PanelStyle.muted).multilineTextAlignment(.center)
                .frame(maxWidth: 330)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func openFluidVoice() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.FluidApp.app") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
