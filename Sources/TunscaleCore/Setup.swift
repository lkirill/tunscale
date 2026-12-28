import Foundation

public enum SetupError: Error, Equatable, LocalizedError {
    /// The user closed the password dialog.
    case cancelled
    case failed(String)
    public var errorDescription: String? {
        switch self {
        case .cancelled: "Cancelled"
        case .failed(let why): why
        }
    }
}

enum ServiceFiles {
    /// The path and arguments travel as argv and are quoted by AppleScript, never pasted into code.
    static let script = """
    on run argv
      set cmd to ""
      repeat with a in argv
        set cmd to cmd & quoted form of (a as text) & " "
      end repeat
      do shell script cmd with prompt "Tunscale wants to change its network services." with administrator privileges
    end run
    """

    /// osascript reports "12:34: execution error: <message> (<code>)"; -128 means cancelled.
    static func error(from output: String) -> SetupError {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("(-128)") { return .cancelled }
        if let r = text.range(of: "execution error: ") { text = String(text[r.upperBound...]) }
        text = text.replacing(/\s*\(-?\d+\)$/, with: "")
        return .failed(text.isEmpty ? "The service could not be changed." : text)
    }
}

public enum Command {
    public struct Result: Sendable { public var status: Int32; public var output: String; public var errors: String }

    public static func run(_ path: String, _ arguments: [String]) async -> Result {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process(), out = Pipe(), err = Pipe()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = arguments
                p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = err
                do { try p.run() } catch { return cont.resume(returning: Result(status: -1, output: "", errors: error.localizedDescription)) }
                // Our commands print little on stderr, so reading in turn cannot fill a pipe.
                let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: Result(status: p.terminationStatus, output: String(decoding: o, as: UTF8.self), errors: String(decoding: e, as: UTF8.self)))
            }
        }
    }
}
