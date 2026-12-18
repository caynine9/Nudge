import Darwin
import Foundation

let arguments = ProcessInfo.processInfo.arguments
if let providerFlag = arguments.firstIndex(of: "--provider"), arguments.indices.contains(providerFlag + 1),
   arguments[providerFlag + 1] == "claude" {
    if arguments.contains("--statusline") { runClaudeStatusLine() }
    runClaudeHook()
}
guard let eventFlag = arguments.firstIndex(of: "--event"),
      arguments.indices.contains(eventFlag + 1),
      let event = CodexHookEvent(rawValue: arguments[eventFlag + 1]) else {
    finish(includeNeutralJSON: false)
}

let bridgeStart = DispatchTime.now().uptimeNanoseconds
let deadline = bridgeStart + 250_000_000
let responseDeadline = bridgeStart + 10_000_000_000
do {
    let input = try readStandardInput(deadline: deadline)
    if event == .permissionRequest, arguments.contains("--permission-actions") {
        let remaining = remainingSeconds(until: responseDeadline)
        let budgetMilliseconds = max(1, min(PermissionRequestMessage.maximumBudgetMilliseconds,
                                            Int(remaining * 1_000)))
        let request = try CodexHookAdapter().permissionRequest(from: input, budgetMilliseconds: budgetMilliseconds)
        guard BridgeProcessor.forwardPermission(input, request: request, socketPath: socketPath,
                                                timeout: min(0.25, remaining)) else {
            finish(includeNeutralJSON: false)
        }
        let decision = try? PermissionSocketTransport.exchange(request, timeout: remainingSeconds(until: responseDeadline))
        if let decision, let output = BridgeProcessor.hookOutput(for: decision) {
            FileHandle.standardOutput.write(output)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        finish(includeNeutralJSON: false)
    }
    if DispatchTime.now().uptimeNanoseconds < deadline {
        let remaining = Double(deadline - DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        _ = BridgeProcessor.forward(input, expectedEvent: event, socketPath: socketPath, timeout: remaining, now: Date())
    }
} catch {
    // The bridge never writes provider data or diagnostics back into Codex.
}
finish(includeNeutralJSON: event == .stop)

/// Claude mode: forward within the same 250 ms budget and exit 0 with no stdout, whatever happens.
@MainActor func runClaudeHook() -> Never {
    let arguments = ProcessInfo.processInfo.arguments
    guard let eventFlag = arguments.firstIndex(of: "--event"), arguments.indices.contains(eventFlag + 1),
          let event = ClaudeHookEvent(rawValue: arguments[eventFlag + 1]) else { finish(includeNeutralJSON: false) }
    let deadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
    if let input = try? readStandardInput(deadline: deadline) {
        let remaining = remainingSeconds(until: deadline)
        if remaining > 0 {
            _ = BridgeProcessor.forwardClaude(input, expectedEvent: event, socketPath: socketPath, timeout: remaining)
        }
    }
    finish(includeNeutralJSON: false)
}

/// Claude status line mode. Forwards a usage sample to Nudge, then (when Nudge replaced a status
/// line the user already had) runs that original command with the same input and passes its output
/// through, so the visible status line is unchanged. Never fails the status line because of Nudge.
@MainActor func runClaudeStatusLine() -> Never {
    let arguments = ProcessInfo.processInfo.arguments
    let start = DispatchTime.now().uptimeNanoseconds
    let input = (try? readStandardInput(deadline: start + 400_000_000)) ?? Data()
    let forwardBudget = min(0.15, remainingSeconds(until: start + 400_000_000))
    if !input.isEmpty, forwardBudget > 0,
       let envelope = try? ClaudeStatusLineAdapter().envelope(from: input) {
        try? UnixSocketTransport.send(envelope, to: socketPath, timeout: forwardBudget)
    }
    if let flag = arguments.firstIndex(of: "--chain-file"), arguments.indices.contains(flag + 1),
       let command = ClaudeStatusLineChain.command(atPath: arguments[flag + 1]) {
        let output = runChainedStatusLine(command, input: input, timeout: 1.5)
        if !output.isEmpty { FileHandle.standardOutput.write(output) }
    }
    finish(includeNeutralJSON: false)
}

func runChainedStatusLine(_ command: String, input: Data, timeout: TimeInterval) -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return Data() }
    DispatchQueue.global().async {
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
    }
    let reader = DispatchQueue(label: "nudge.statusline.read")
    var collected = Data()
    let group = DispatchGroup()
    group.enter()
    reader.async {
        while collected.count <= 64 * 1024 {
            guard let chunk = try? stdout.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty else { break }
            collected.append(chunk)
        }
        group.leave()
    }
    if group.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        _ = group.wait(timeout: .now() + 0.2)
        return Data()
    }
    process.waitUntilExit()
    return collected
}

func remainingSeconds(until deadline: UInt64) -> TimeInterval {
    let now = DispatchTime.now().uptimeNanoseconds
    return now >= deadline ? 0 : Double(deadline - now) / 1_000_000_000
}

var socketPath: String {
    #if DEBUG
    if let testPath = ProcessInfo.processInfo.environment["NUDGE_TEST_SOCKET_PATH"], testPath.hasPrefix("/tmp/") {
        return testPath
    }
    #endif
    return BridgeProcessor.socketPath
}

func finish(includeNeutralJSON: Bool) -> Never {
    // Stop requires JSON on stdout; other hooks can safely complete with no output.
    if includeNeutralJSON { FileHandle.standardOutput.write(Data("{}\n".utf8)) }
    exit(EXIT_SUCCESS)
}

func readStandardInput(deadline: UInt64) throws -> Data {
    let flags = fcntl(STDIN_FILENO, F_GETFL)
    guard flags >= 0, fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else { throw WireError.unavailable }
    var input = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let result = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(STDIN_FILENO, raw.baseAddress, raw.count)
        }
        if result > 0 {
            guard input.count + result <= 1_048_576 else { throw HookPayloadError.inputTooLarge }
            input.append(contentsOf: buffer.prefix(result))
            continue
        }
        if result == 0 { return input }
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw WireError.timedOut }
            let milliseconds = Int32(max(1, min((deadline - now + 999_999) / 1_000_000, 250)))
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, milliseconds)
            if ready > 0 { continue }
            if ready == 0 { throw WireError.timedOut }
            if errno != EINTR { throw WireError.unavailable }
            continue
        }
        throw WireError.unavailable
    }
}
