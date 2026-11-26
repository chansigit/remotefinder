import Foundation
import Darwin

signal(SIGPIPE, SIG_IGN)

func cpuTime() -> Double {
    var usage = rusage()
    precondition(getrusage(RUSAGE_SELF, &usage) == 0)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

func assertIdle(_ client: SFTPClient, _ label: String) throws {
    try withExtendedLifetime(client) {
        Thread.sleep(forTimeInterval: 0.2) // Let the EOF callback and process exit settle.
        let before = cpuTime()
        Thread.sleep(forTimeInterval: 0.8)
        let spent = cpuTime() - before
        print("\(label): \(String(format: "%.4f", spent)) CPU seconds during 0.8 seconds idle")
        guard spent < 0.15 else { throw RemoteError("FAIL: idle stderr monitoring is spinning (\(label))") }
    }
}

do {
    let closedStderr = SFTPClient(serverExecutable: "/usr/bin/python3", arguments: ["-c", "import os; os.write(2,b'EOF diagnostic fixture\\n'); os.close(2); os.execv('/usr/libexec/sftp-server',['sftp-server'])"])
    defer { closedStderr.cancel() }
    try closedStderr.start()
    try assertIdle(closedStderr, "stderr closed while SFTP remains connected")
    precondition(closedStderr.isUsable)
    _ = try closedStderr.realpath(".")
    precondition(closedStderr.diagnosticMessage(RemoteError("fixture")).contains("EOF diagnostic fixture"))

    let exited = SFTPClient(serverExecutable: "/usr/libexec/sftp-server")
    try exited.start(); exited.cancel()
    try assertIdle(exited, "cancelled session retained by its owner")
    precondition(!exited.isUsable)
    print("PASS: stderr EOF stops idle CPU spin, preserves diagnostics and keeps SFTP usable")
} catch {
    fputs("\(error.localizedDescription)\n", stderr); exit(1)
}
