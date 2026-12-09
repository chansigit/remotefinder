import Foundation

struct BrowserSession: Codable, Equatable {
    var tabs: [ConnectionProfile?]
    var selectedIndex: Int
    static func load(from defaults: UserDefaults = .standard) -> BrowserSession? {
        guard let data = defaults.data(forKey: "browserSession"), data.count <= 4 * 1024 * 1024,
              var session = try? JSONDecoder().decode(Self.self, from: data), session.tabs.count <= 512 else { return nil }
        for connection in session.tabs.compactMap({ $0 }) {
            guard (try? connection.arguments()) != nil else { return nil }
        }
        session.selectedIndex = min(max(0, session.selectedIndex), max(0, session.tabs.count - 1))
        return session
    }
    func save(to defaults: UserDefaults = .standard) {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self), data != defaults.data(forKey: "browserSession") else { return }
        defaults.set(data, forKey: "browserSession")
    }
}
