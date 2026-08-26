import SwiftUI

struct SnippetsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snippets: [CommandSnippet] = SnippetStore.load()
    @State private var editing: CommandSnippet?
    @State private var showingEditor = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(snippets) { snippet in
                        Button {
                            editing = snippet
                            showingEditor = true
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(snippet.title)
                                    .font(.headline)
                                    .foregroundColor(AppTheme.white)
                                Text(snippet.command)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(AppTheme.muted)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .onDelete { indexSet in
                        snippets.remove(atOffsets: indexSet)
                        SnippetStore.save(snippets)
                    }
                } footer: {
                    Text("Snippets appear on the terminal toolbar. Tap one to send it as a command.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.bg)
            .navigationTitle("Snippets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = nil
                        showingEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingEditor) {
                SnippetEditorView(snippet: editing) { result in
                    if let existing = editing, let idx = snippets.firstIndex(of: existing) {
                        snippets[idx] = result
                    } else {
                        snippets.append(result)
                    }
                    SnippetStore.save(snippets)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct SnippetEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let snippet: CommandSnippet?
    var onSave: (CommandSnippet) -> Void

    @State private var title: String = ""
    @State private var command: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Label") {
                    TextField("htop", text: $title)
                }
                Section("Command") {
                    TextEditor(text: $command)
                        .font(.system(size: 14, design: .monospaced))
                        .frame(minHeight: 80)
                    Text("Sent to the remote shell as-is. A return is appended automatically.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle(snippet == nil ? "New Snippet" : "Edit Snippet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var item = snippet ?? CommandSnippet(title: title, command: command)
                        item.title = title
                        item.command = command
                        onSave(item)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty
                              || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear {
            if let snippet {
                title = snippet.title
                command = snippet.command
            }
        }
        .preferredColorScheme(.dark)
    }
}
