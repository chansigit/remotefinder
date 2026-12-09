import Foundation
import Darwin
signal(SIGPIPE, SIG_IGN)
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("RF-address-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
func rejects(_ label: String, _ action: () throws -> Void) {
    do { try action(); fatalError("Expected failure: " + label) } catch {}
}
let names = RemoteAddress.variables(in: "$GROUP_HOME/${USER}/$GROUP_HOME/file with spaces")
precondition(names == ["GROUP_HOME", "USER"])
let expanded = try RemoteAddress.expand("$GROUP_HOME/${USER}/index.html", values: ["GROUP_HOME": "/a b/$literal", "USER": "名字"])
precondition(expanded == "/a b/$literal/名字/index.html", "values expand once and retain embedded spaces and dollar signs")
rejects("undefined variable") { _ = try RemoteAddress.expand("$MISSING/a", values: [:]) }
rejects("empty variable") { _ = try RemoteAddress.expand("${EMPTY}/a", values: ["EMPTY": ""]) }
let suite = "RF-variable-tests-\(UUID().uuidString)", profile = ConnectionProfile(host: "fixture", user: "user")
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let aliases = try RemotePathVariables.parse("GROUP_HOME=/home/group with spaces\nPROJECT=/home/data=a\n")
precondition(aliases["PROJECT"] == "/home/data=a")
RemotePathVariables.save(aliases, for: profile, to: defaults)
precondition(RemotePathVariables.load(profile, from: defaults) == aliases)
precondition(RemotePathVariables.load(ConnectionProfile(host: "other", user: "user"), from: defaults).isEmpty)
precondition(RemotePathVariables.load(ConnectionProfile(host: "fixture", user: "another"), from: defaults).isEmpty)
rejects("invalid name") { _ = try RemotePathVariables.parse("A;touch bad=/data") }
rejects("relative path") { _ = try RemotePathVariables.parse("GROUP_HOME=relative") }
rejects("duplicate variable") { _ = try RemotePathVariables.parse("A=/one\nA=/two") }
RemotePathVariables.save([:], for: profile, to: defaults)
precondition(RemotePathVariables.load(profile, from: defaults).isEmpty)
let board = root.appendingPathComponent("group space/board")
try fm.createDirectory(at: board, withIntermediateDirectories: true)
try Data("html".utf8).write(to: board.appendingPathComponent("index.html"))
try fm.createSymbolicLink(at: root.appendingPathComponent("alias.html"), withDestinationURL: board.appendingPathComponent("index.html"))
let literal = root.appendingPathComponent("$GROUP_HOME ")
try fm.createDirectory(at: literal, withIntermediateDirectories: true)
let client = SFTPClient(serverExecutable: "/usr/libexec/sftp-server", remoteEnvironment: ["GROUP_HOME": root.appendingPathComponent("group space").path])
try client.start(); defer { client.cancel() }
let directory = try client.realpath(board.path)
let r1 = try client.browsingDestination(" \t$GROUP_HOME/board/ \n", current: root.path, home: root.path, typed: true)
precondition(r1.directory == directory && r1.file == nil)
let r2 = try client.browsingDestination(" ${GROUP_HOME}/board/index.html ", current: "/", home: root.path, typed: true)
precondition(r2.directory == directory && r2.file == "index.html")
let r3 = try client.browsingDestination("~/alias.html", current: "/", home: root.path, typed: true)
let rootPath = try client.realpath(root.path)
precondition(r3.directory == rootPath && r3.file == "alias.html")
let r4 = try client.browsingDestination(literal.path, current: root.path, home: root.path)
precondition(r4.directory.hasSuffix("/$GROUP_HOME "), "clicking a literal name does not expand or trim it")
rejects("missing target") { _ = try client.browsingDestination("$GROUP_HOME/missing.txt", current: root.path, home: root.path, typed: true) }
print("PASS: whitespace, variables, one-pass substitution, literal names, SFTP-only variable mappings, persistent connection/account isolation, validation, missing/empty variables, real SFTP directories/files/symlinks")
