import Foundation
import ServiceManagement

public enum DaemonService {
    public enum State: Equatable { case missing, approval, installed, update, conflict }
    static let label = "net.tunscale.tunscaled"
    static let plist = label + ".plist"
    static var managed: Bool { Bundle.main.object(forInfoDictionaryKey: "TunscaleManagedService") as? Bool == true }
    static var job: SMAppService { .daemon(plistName: plist) }
    static var local: Bool { FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/" + plist) }

    public static func state() async -> State {
        if managed {
            if local { return .conflict }
            switch job.status {
            case .enabled: return .installed
            case .requiresApproval: return .approval
            default: return .missing
            }
        }
        guard local else { return .missing }
        let info = await Command.run("/usr/bin/codesign", ["-d", "-vvv", Bundle.main.bundlePath])
        let hash = info.errors.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("CDHash=") })
        let args = NSDictionary(contentsOfFile: "/Library/LaunchDaemons/" + plist)?["ProgramArguments"] as? [String]
        guard let hash, args == ["/Library/PrivilegedHelperTools/" + label, "serve-service",
                                 String(getuid()), String(hash.dropFirst(7))] else { return .update }
        // bootstrap can fail after both files were installed.
        let registration = await Command.run("/bin/launchctl", ["print", "system/" + label])
        return registration.status == 0 ? .installed : .update
    }

    public static func change(install: Bool) async throws {
        if managed && !local {
            if install {
                if job.status == .enabled { try await job.unregister() }
                do { try job.register() }
                catch { if job.status != .requiresApproval { throw error } }
            } else { try await job.unregister() }
            return
        }
        guard !managed || !install else { throw SetupError.failed("Remove the local service first.") }
        let script = Bundle.main.bundleURL.appending(path: "Contents/Resources/service/tunscaled-service")
        let result = await Command.run("/usr/bin/osascript", ["-e", ServiceFiles.script, script.path,
                                                               install ? "install" : "remove", String(getuid())])
        if result.status != 0 { throw ServiceFiles.error(from: result.errors) }
    }

    public static func openApproval() { SMAppService.openSystemSettingsLoginItems() }
}
