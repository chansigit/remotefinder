import Foundation

struct RemoteAddress {
    private static let expression = try! NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)"#)
    static func variables(in input: String) -> [String] {
        let text = input as NSString
        return Array(Set(expression.matches(in: input, range: NSRange(location: 0, length: text.length)).map {
            text.substring(with: $0.range(at: $0.range(at: 1).location == NSNotFound ? 2 : 1))
        })).sorted()
    }
    static func expand(_ input: String, values: [String: String]) throws -> String {
        let text = input as NSString
        var result = input
        for match in expression.matches(in: input, range: NSRange(location: 0, length: text.length)).reversed() {
            let name = text.substring(with: match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1))
            guard let value = values[name], !value.isEmpty else { throw RemoteError("目录变量 $\(name) 尚未设置。请在“文件 → 目录变量…”保存它对应的远程目录，或直接输入完整路径。") }
            result = (result as NSString).replacingCharacters(in: match.range, with: value)
        }
        guard !result.contains("\0"), result.utf8.count <= 65536 else { throw RemoteError("远程路径无效或过长。") }
        return result
    }
}

// SFTP has no shell-environment API. These explicit per-connection aliases work on restricted DTNs.
struct RemotePathVariables {
    static func key(_ profile: ConnectionProfile) -> String { "pathVariables." + Data([profile.host, profile.user, profile.port].joined(separator: "\0").utf8).base64EncodedString() }
    static func load(_ profile: ConnectionProfile, from defaults: UserDefaults = .standard) -> [String: String] {
        guard let data = defaults.data(forKey: key(profile)), let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return values
    }
    static func save(_ values: [String: String], for profile: ConnectionProfile, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: key(profile)) }
    }
    static func parse(_ text: String) throws -> [String: String] {
        var values: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw RemoteError("每行请填写：变量名=/远程目录") }
            let name = parts[0].trimmingCharacters(in: .whitespaces), path = parts[1].trimmingCharacters(in: .whitespaces)
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  path.hasPrefix("/"), !path.contains("\0"), path.utf8.count <= 65536 else { throw RemoteError("变量名只能使用字母、数字和下划线，不能以数字开头；目录必须以 / 开头。") }
            guard values[name] == nil else { throw RemoteError("变量 \(name) 重复，请只保留一行。") }
            values[name] = path
        }
        return values
    }
}
