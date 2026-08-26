import Foundation

struct CommandSnippet: Identifiable, Codable, Equatable, Hashable {
    var id: UUID
    var title: String
    var command: String

    init(id: UUID = UUID(), title: String, command: String) {
        self.id = id
        self.title = title
        self.command = command
    }
}

enum SnippetStore {
    private static let key = "commandSnippets"
    private static let seededKey = "commandSnippetsSeeded"

    static func load() -> [CommandSnippet] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([CommandSnippet].self, from: data) else {
            return []
        }
        return items
    }

    static func save(_ items: [CommandSnippet]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func seedIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }
        if load().isEmpty {
            save([
                CommandSnippet(title: "ls", command: "ls -lah"),
                CommandSnippet(title: "htop", command: "htop"),
                CommandSnippet(title: "df", command: "df -h"),
                CommandSnippet(title: "git", command: "git status"),
                CommandSnippet(title: "docker", command: "docker ps"),
                CommandSnippet(title: "tail", command: "tail -f /var/log/syslog"),
            ])
        }
        UserDefaults.standard.set(true, forKey: seededKey)
    }
}
