import AppKit
import CryptoKit
import Foundation
import Security


/// A dotted version like "1.0", "1.10.2" or "v1.1" (leading v ignored).
struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    let components: [Int]

    init?(_ string: String) {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.first == "v" || s.first == "V" { s.removeFirst() }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var nums: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else { return nil }
            nums.append(n)
        }
        components = nums
    }

    var description: String { components.map(String.init).joined(separator: ".") }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.components.count, b.components.count)
        for i in 0..<n {
            let x = i < a.components.count ? a.components[i] : 0
            let y = i < b.components.count ? b.components[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }
}

/// The parts of GitHub's "latest release" response the updater needs.
struct GitHubRelease: Decodable, Sendable {
    let tagName: String
    let htmlURL: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    struct Asset: Decodable, Sendable {
        let name: String
        let browserDownloadURL: URL
        let size: Int?
        enum CodingKeys: String, CodingKey { case name, size, browserDownloadURL = "browser_download_url" }
    }

    enum CodingKeys: String, CodingKey {
        case draft, prerelease, assets
        case tagName = "tag_name"
        case htmlURL = "html_url"
    }
}

/// An update the app can install in place.
struct AvailableUpdate: Equatable, Sendable {
    let version: String
    let notesURL: URL
    let archiveURL: URL
    let checksumURL: URL?
    let archiveSize: Int?

    init(version: String, notesURL: URL, archiveURL: URL, checksumURL: URL?, archiveSize: Int?) {
        self.version = version
        self.notesURL = notesURL
        self.archiveURL = archiveURL
        self.checksumURL = checksumURL
        self.archiveSize = archiveSize
    }
}

enum UpdateCheck {
    /// The zipped app attached to each release (not the DMG).
    static let archiveName = "BraceBox.app.zip"
    static let checksumName = "BraceBox.app.zip.sha256"

    /// The update to offer, or nil when the release isn't newer or can't be installed in place.
    static func evaluate(_ release: GitHubRelease, currentVersion: String) -> AvailableUpdate? {
        guard !release.draft, !release.prerelease,
              let latest = AppVersion(release.tagName),
              let current = AppVersion(currentVersion),
              current < latest,
              let archive = release.assets.first(where: { $0.name == archiveName })
        else { return nil }
        return AvailableUpdate(
            version: latest.description,
            notesURL: release.htmlURL,
            archiveURL: archive.browserDownloadURL,
            checksumURL: release.assets.first(where: { $0.name == checksumName })?.browserDownloadURL,
            archiveSize: archive.size)
    }

    /// The SHA-256 hex digest in a `shasum -a 256` line.
    static func parseChecksum(_ text: String) -> String? {
        text.split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased() }
            .first { $0.count == 64 && $0.allSatisfy(\.isHexDigit) }
    }
}


/// Checks GitHub Releases for a newer version and updates the app in place:
/// download the zipped app (not the DMG) → verify checksum, bundle id, version and
/// code signature → swap the bundle after quitting → relaunch.
extension Notification.Name {
    /// The updater found (or lost) an update, or started or finished checking or installing.
    static let updaterChanged = Notification.Name("BraceBoxUpdaterChanged")
}

@MainActor
final class Updater {
    static let shared = Updater()

    enum Phase: Equatable {
        case idle, checking, downloading, installing
        /// Downloaded and verified; it goes in when BraceBox quits (a quit to restart was cancelled,
        /// e.g. to keep an unsaved document).
        case ready
        case failed(String)
    }

    /// The verified new app, waiting for BraceBox to quit.
    private var staged: (app: URL, workDir: URL)?
    /// Open the new version once it's in (a restart, not a plain quit).
    private var relaunchAfterSwap = false

    private(set) var available: AvailableUpdate? { didSet { if available != oldValue { changed() } } }
    private(set) var phase: Phase = .idle { didSet { if phase != oldValue { changed() } } }
    private(set) var lastChecked: Date? { didSet { changed() } }
    private(set) var lastCheckError: String? { didSet { if lastCheckError != oldValue { changed() } } }

    private func changed() { NotificationCenter.default.post(name: .updaterChanged, object: self) }

    private var timer: Timer?
    private static let checkInterval: TimeInterval = 12 * 60 * 60   // plus once at launch

    static let feedURL: URL = {
        #if DEBUG
        // Debug builds can point at a local fake release (file:// URLs) for testing.
        if let s = ProcessInfo.processInfo.environment["BB_UPDATE_FEED"], let u = URL(string: s) { return u }
        #endif
        return URL(string: "https://api.github.com/repos/oknicedev/bracebox/releases/latest")!
    }()

    var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// Updating in place needs a real .app bundle (not `swift run`).
    var canUpdateInPlace: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    #if DEBUG
    func debugSetAvailable(_ update: AvailableUpdate?, phase: Phase = .idle) {
        available = update
        self.phase = phase
        lastChecked = Date().addingTimeInterval(-300)
    }
    #endif

    // MARK: Checking

    func start() {
        guard canUpdateInPlace else { return }
        Task { try? await Task.sleep(for: .seconds(3)); await check() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["BB_UPDATE_AUTOINSTALL"] != nil {
            Task {
                try? await Task.sleep(for: .seconds(4))
                if available != nil { installAndRestart() }
            }
        }
        #endif
    }

    /// Re-checks if the last check is older than the regular interval (e.g. when Settings opens).
    func checkIfStale() {
        guard timer != nil else { return }   // not started (dev runs, demos)
        if let last = lastChecked, Date().timeIntervalSince(last) < Self.checkInterval { return }
        Task { await check() }
    }

    func check() async {
        switch phase { case .downloading, .installing, .checking: return; default: break }
        phase = .checking
        defer { if phase == .checking { phase = .idle } }
        do {
            var request = URLRequest(url: Self.feedURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("BraceBox/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                available = nil   // no releases published yet
            } else {
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw UpdateError("GitHub answered \(http.statusCode)")
                }
                let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                available = UpdateCheck.evaluate(release, currentVersion: currentVersion)
            }
            lastChecked = Date()
            lastCheckError = nil
            #if DEBUG
            NSLog("BraceBox: update check (\(Self.feedURL.absoluteString)) → \(available.map { "v\($0.version) available" } ?? "up to date")")
            #endif
        } catch {
            lastCheckError = "Couldn't check for updates: \(error.localizedDescription)"
            NSLog("BraceBox: update check failed: \(error)")
        }
    }

    // MARK: Installing

    /// Downloads and verifies the update, then quits (documents with unsaved changes ask first)
    /// and reopens as the new version. The bundle is only swapped once BraceBox is really quitting.
    func installAndRestart() {
        guard let update = available, canUpdateInPlace else { return }
        switch phase { case .downloading, .installing: return; default: break }
        if staged != nil { restart(); return }
        phase = .downloading
        let target = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.oknice.bracebox"
        Task {
            do {
                staged = try await Self.prepare(update, target: target, bundleID: bundleID)
                restart()
            } catch {
                NSLog("BraceBox: update to \(update.version) refused: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func restart() {
        phase = .installing
        relaunchAfterSwap = true
        NSApp.terminate(nil)
        // Still here a moment later: the quit was cancelled (say, to keep an unsaved document).
        // The update stays ready and goes in at the next quit, without reopening.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.phase == .installing else { return }
            self.relaunchAfterSwap = false
            self.phase = .ready
        }
    }

    /// From applicationWillTerminate: if an update is waiting, hand it to the swap helper.
    func appWillTerminate() {
        guard let staged else { return }
        do {
            try Self.launchSwap(newApp: staged.app, target: Bundle.main.bundleURL, workDir: staged.workDir, relaunch: relaunchAfterSwap)
        } catch {
            NSLog("BraceBox: couldn't start the update helper: \(error.localizedDescription)")
        }
    }

    struct UpdateError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Downloads and verifies the new app off the main thread. Nothing on disk outside
    /// the caches folder is touched until every check has passed.
    private nonisolated static func prepare(_ update: AvailableUpdate, target: URL, bundleID: String) async throws -> (app: URL, workDir: URL) {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: target.path) else {
            throw UpdateError("BraceBox can't replace itself in \(parent.path). Move it to Applications, then try again.")
        }
        try checkSource(update.archiveURL)
        guard let checksumURL = update.checksumURL else { throw UpdateError("This release has no checksum, so it can't be verified.") }
        try checkSource(checksumURL)

        let workDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "BraceBox/Update-\(update.version)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        var success = false
        defer { if !success { try? fm.removeItem(at: workDir) } }

        let session = URLSession(configuration: .ephemeral)
        // 1. Download the zipped app and its checksum.
        let (tmp, response) = try await session.download(from: update.archiveURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateError("Download failed (\(http.statusCode))")
        }
        let archive = workDir.appending(path: UpdateCheck.archiveName)
        try fm.moveItem(at: tmp, to: archive)
        let (sumData, _) = try await session.data(from: checksumURL)
        guard let expected = UpdateCheck.parseChecksum(String(decoding: sumData, as: UTF8.self)) else {
            throw UpdateError("The release checksum is unreadable.")
        }

        // 2. Checksum.
        let actual = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw UpdateError("The download doesn't match the release checksum.") }

        // 3. Unzip.
        let unpacked = workDir.appending(path: "unpacked", directoryHint: .isDirectory)
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path])
        let app = unpacked.appending(path: target.lastPathComponent)
        let fallback = unpacked.appending(path: "BraceBox.app")
        let newApp = fm.fileExists(atPath: app.path) ? app : fallback
        guard fm.fileExists(atPath: newApp.path), let info = Bundle(url: newApp)?.infoDictionary else {
            throw UpdateError("The download doesn't contain BraceBox.app.")
        }

        // 4. Same app, expected version.
        guard info["CFBundleIdentifier"] as? String == bundleID else { throw UpdateError("The download is a different app.") }
        guard let v = info["CFBundleShortVersionString"] as? String, AppVersion(v) == AppVersion(update.version) else {
            throw UpdateError("The download is the wrong version.")
        }

        // 5. Valid signature from the same signer as the running app.
        try verifySignature(of: newApp, bundleID: bundleID)

        success = true
        return (newApp, workDir)
    }

    /// Only download from GitHub over HTTPS (debug builds may also use local files for testing).
    private nonisolated static func checkSource(_ url: URL) throws {
        #if DEBUG
        if url.isFileURL { return }
        #endif
        guard url.scheme == "https", url.host == "github.com" else {
            throw UpdateError("Refusing to download an update from \(url.host ?? url.absoluteString).")
        }
    }

    private nonisolated static func verifySignature(of app: URL, bundleID: String) throws {
        // The update must come from the same signer as the running copy:
        // the same Apple team, or the same certificate for self-signed builds.
        // Ad-hoc copies have no signer to compare, so only the app ID is checked.
        var requirementText = "identifier \"\(bundleID)\""
        switch currentSigner() {
        case .team(let team):
            requirementText += " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        case .certificate(let sha1):
            requirementText += " and certificate leaf = H\"\(sha1)\""
        case .adhoc:
            break
        }
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess
        else { throw UpdateError("Couldn't read the new app's signature.") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(staticCode, flags, requirement, &error)
        error?.release()
        switch status {
        case errSecSuccess: return
        case errSecCSReqFailed:
            throw UpdateError("The update isn't signed with the same certificate as this copy of BraceBox, so it wasn't installed.")
        case errSecCSUnsigned:
            throw UpdateError("The update isn't signed, so it wasn't installed.")
        default:
            throw UpdateError("The update's signature is damaged or invalid (code \(status)), so it wasn't installed.")
        }
    }

    enum Signer: Equatable { case team(String), certificate(sha1: String), adhoc }

    /// Who signed the running app: an Apple team, a specific (e.g. self-signed) certificate, or nobody.
    nonisolated static func currentSigner() -> Signer {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any]
        else { return .adhoc }
        if let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty { return .team(team) }
        if let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            let der = SecCertificateCopyData(leaf) as Data
            return .certificate(sha1: Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined())
        }
        return .adhoc
    }

    private nonisolated static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError("\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(p.terminationStatus)).") }
    }

    /// Starts a tiny helper that waits for BraceBox to quit, swaps the bundles
    /// (restoring the old one if anything fails) and relaunches.
    private static func launchSwap(newApp: URL, target: URL, workDir: URL, relaunch: Bool) throws {
        let script = workDir.appending(path: "swap.sh")
        try """
        #!/bin/sh
        PID="$1"; NEW="$2"; TARGET="$3"; WORK="$4"; RELAUNCH="$5"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i+1)); done
        kill -0 "$PID" 2>/dev/null && exit 0   # still running: leave everything as it is
        OLD="$TARGET.bb-old"
        rm -rf "$OLD"
        if mv "$TARGET" "$OLD"; then
          if mv "$NEW" "$TARGET"; then rm -rf "$OLD"; else mv "$OLD" "$TARGET"; fi
        fi
        rm -rf "$WORK"
        if [ "$RELAUNCH" != "1" ]; then
          :
        elif [ -n "$BB_UPDATE_AUTOINSTALL" ]; then
          "$TARGET/Contents/MacOS/BraceBox" >/dev/null 2>&1 &   # test runs: keep the test environment
        else
          /usr/bin/open "$TARGET"
        fi
        """.write(to: script, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), newApp.path, target.path, workDir.path, relaunch ? "1" : "0"]
        try p.run()
    }
}
