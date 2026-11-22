import AppKit
import SwiftUI

// Análise Profunda: disk map, large/old/duplicate files and (on this Mac) app uninstall, served by
// the Rust agent (homelab-agentd ≥ 2.1) on :7420 of each node. Contract: API-DEEP-ANALYSIS.md.

// MARK: - Contract models

struct DiskVolume: Codable, Equatable, Identifiable {
    var mount: String
    var fs: String?
    var totalBytes: Int
    var usedBytes: Int
    var freeBytes: Int
    var id: String { mount }
    var usedFraction: Double { totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0 }
}

struct DiskSuggestedRoot: Codable, Equatable, Identifiable {
    var path: String
    var label: String
    var id: String { path }
}

struct DiskVolumesResponse: Codable, Equatable {
    var ok: Bool?
    var home: String?
    var volumes: [DiskVolume]
    var suggestedRoots: [DiskSuggestedRoot]?
}

struct DiskScanProgress: Codable, Equatable {
    var files: Int
    var dirs: Int
    var bytes: Int
    var errors: Int?
    var elapsedMs: Int
}

struct DiskScanStatus: Codable, Equatable {
    var ok: Bool?
    var root: String
    var status: String
    var progress: DiskScanProgress?
    var finishedAt: Int?
    var error: String?
    var isDone: Bool { status == "done" }
    var isScanning: Bool { status == "scanning" }
}

struct DiskTreeNode: Codable, Equatable, Identifiable {
    var name: String
    var path: String?
    var kind: String
    var sizeBytes: Int
    var files: Int?
    var dirs: Int?
    var modified: Int?
    var share: Double?
    var id: String { path ?? "other:" + name }
    var isDir: Bool { kind == "dir" }
    var isOther: Bool { kind == "other" || path == nil }
}

struct DiskTreeResponse: Codable, Equatable {
    var ok: Bool?
    var root: String
    var path: String
    var parent: String?
    var sizeBytes: Int
    var files: Int?
    var dirs: Int?
    var modified: Int?
    var children: [DiskTreeNode]
}

struct DiskFileRow: Codable, Equatable, Identifiable {
    var path: String
    var name: String
    var sizeBytes: Int
    var modified: Int?
    var accessed: Int?
    var ext: String?
    var id: String { path }
}

struct DiskFilesResponse: Codable, Equatable {
    var ok: Bool?
    var files: [DiskFileRow]
}

struct DuplicateFile: Codable, Equatable, Identifiable {
    var path: String
    var modified: Int?
    var id: String { path }
}

struct DuplicateGroup: Codable, Equatable, Identifiable {
    var hash: String
    var sizeBytes: Int
    var count: Int
    var wastedBytes: Int
    /// false: a file over 1 GiB matched by sampling only ("provável duplicata"); never pre-selected.
    var verified: Bool?
    var files: [DuplicateFile]
    var id: String { hash }
    var isVerified: Bool { verified != false }
}

struct DiskDuplicatesResponse: Codable, Equatable {
    var ok: Bool?
    var wastedBytes: Int
    var hashedFiles: Int?
    var elapsedMs: Int?
    var groups: [DuplicateGroup]
}

struct FSDeleteItem: Codable, Equatable {
    var path: String
    var ok: Bool
    var sizeBytes: Int?
    var error: String?
}

struct FSDeleteResponse: Codable, Equatable {
    var ok: Bool
    var freedBytes: Int?
    var results: [FSDeleteItem]?
    var error: String?
}

struct AppLeftover: Codable, Equatable, Identifiable {
    var path: String
    var sizeBytes: Int
    var id: String { path }
}

struct InstalledApp: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var bundleId: String?
    var version: String?
    var sizeBytes: Int
    var leftoverBytes: Int
    var system: Bool?
    var leftovers: [AppLeftover]?
    var id: String { path }
    var isSystem: Bool { system == true }
    var totalBytes: Int { sizeBytes + leftoverBytes }
}

struct AppsListResponse: Codable, Equatable {
    var ok: Bool?
    var apps: [InstalledApp]
    var unsupported: Bool?
}

struct AgentHealthInfo: Codable, Equatable {
    var ok: Bool?
    var version: String?
}

struct AgentErrorBody: Codable, Equatable {
    var ok: Bool?
    var error: String?
}

// MARK: - Pure helpers (covered by selftest)

let deepAnalysisMinAgentVersion = "2.1.0"

/// Numeric dotted comparison; "2.1.0-beta" counts as 2.1.0. Unparseable versions are too old.
func agentVersionAtLeast(_ version: String, _ minimum: String) -> Bool {
    func parts(_ s: String) -> [Int]? {
        let core = s.trimmingCharacters(in: .whitespaces).drop { $0 == "v" || $0 == "V" }
        let numeric = core.split(separator: "-").first.map(String.init) ?? ""
        let pieces = numeric.split(separator: ".").map { Int($0) }
        guard !pieces.isEmpty, !pieces.contains(where: { $0 == nil }) else { return nil }
        return pieces.map { $0! }
    }
    guard let a = parts(version), let b = parts(minimum) else { return false }
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return true
}

/// Tailscale addresses of the nodes this app was built for, used when the host has not reported its own yet.
private let knownTailscaleIPs: [(match: [String], ip: String)] = [
    (["raspberry", "rpi", "raspberrypi", "pi"], "100.64.0.20"),
    (["home lab", "homelab", "lab"], "100.64.0.10"),
]

/// Hosts to try for an environment's agent, most reliable first, without duplicates.
/// The local Mac always talks to the loopback agent.
func agentHostCandidates(_ env: HostEnvironment, reportedTailscaleIP: String?) -> [String] {
    if env.isLocalMac { return ["127.0.0.1"] }
    var out: [String] = []
    func add(_ host: String?) {
        guard var h = host?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty else { return }
        if let at = h.lastIndex(of: "@") { h = String(h[h.index(after: at)...]) }
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.contains(":") && !h.contains(".") { return }       // bare IPv6 / odd forms: skip
        if let colon = h.firstIndex(of: ":"), h.filter({ $0 == ":" }).count == 1 { h = String(h[..<colon]) }
        guard !h.isEmpty, h != "localhost", !out.contains(h) else { return }
        out.append(h)
    }
    add(reportedTailscaleIP)
    let words = [env.name, env.tailscaleName ?? "", env.rdpHost, env.id].map { $0.lowercased() }
    for known in knownTailscaleIPs {
        let hit = known.match.contains { m in
            words.contains { w in
                m.count <= 3 ? w.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0 == m } : w.contains(m)
            }
        }
        if hit { add(known.ip); break }
    }
    add(env.rdpHost)
    add(env.tailscaleName)
    add(env.lanHost)
    for target in env.sshTargets { add(target) }
    return out
}

/// HTTP :7420 host candidates for the Raspberry Pi LAN bridge, regardless of which environment is active.
func rpiAgentCandidates(environments: [HostEnvironment]) -> [String] {
    var out: [String] = []
    func add(_ host: String) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !out.contains(h) else { return }
        out.append(h)
    }
    if let rpi = environments.first(where: \.isRpi) {
        for host in agentHostCandidates(rpi, reportedTailscaleIP: nil) { add(host) }
    }
    for fallback in ["100.64.0.20", "192.168.1.123", "demo-rpi.example.ts.net"] {
        add(fallback)
    }
    return out
}

/// Probes the RPi agent candidates in parallel and returns the first reachable HTTP client.
func probeRpiAgentClient(environments: [HostEnvironment], token: String) async -> DeepAgentClient? {
    let hosts = rpiAgentCandidates(environments: environments)
    return await withTaskGroup(of: DeepAgentClient?.self) { group in
        for host in hosts {
            guard let base = URL(string: "http://\(host):7420") else { continue }
            group.addTask {
                let client = DeepAgentClient(base: base, token: token)
                guard let (_, status) = try? await client.raw("api/v1/health", method: "GET", timeout: 4),
                      (200..<300).contains(status) else { return nil }
                return client
            }
        }
        for await result in group {
            if let result { group.cancelAll(); return result }
        }
        return nil
    }
}

/// `HostName` that ~/.ssh/config gives an alias (`ssh -G`), so a LAN-only alias like `rpi` → `demorpi.local`
/// can still reach the agent when the Tailscale path is slow.
func sshConfigHostName(_ alias: String) async -> String? {
    guard validSSHTarget(alias), !alias.contains("@") else { return nil }
    let result = await run("/usr/bin/ssh", ["-G", alias], timeout: 3)
    guard result.ok else { return nil }
    for line in result.output.split(separator: "\n") where line.hasPrefix("hostname ") {
        let host = line.dropFirst("hostname ".count).trimmingCharacters(in: .whitespaces)
        return host.isEmpty || host == alias ? nil : host
    }
    return nil
}

/// Loopback and tailnet addresses: the only transports a sudo password may travel over as job params.
func agentTransportIsPrivate(_ url: URL?) -> Bool {
    guard let host = url?.host?.lowercased() else { return false }
    if host == "127.0.0.1" || host == "localhost" || host == "::1" { return true }
    if host.hasSuffix(".ts.net") { return true }
    let parts = host.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4 else { return false }
    return parts[0] == 100 && (64...127).contains(parts[1])   // 100.64.0.0/10 (CGNAT, Tailscale)
}

/// Breadcrumb trail from the scan root down to `path` (both absolute).
func diskBreadcrumbs(root: String, path: String) -> [(name: String, path: String)] {
    func trimmed(_ p: String) -> String { p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p }
    let root = trimmed(root), path = trimmed(path)
    let rootName = root == "/" ? "/" : (root.split(separator: "/").last.map(String.init) ?? root)
    var crumbs: [(String, String)] = [(rootName, root)]
    guard path != root else { return crumbs }
    let prefix = root == "/" ? "/" : root + "/"
    guard path.hasPrefix(prefix) else { return crumbs }
    var current = root
    for part in path.dropFirst(prefix.count).split(separator: "/") {
        current = current == "/" ? "/" + part : current + "/" + part
        crumbs.append((String(part), current))
    }
    return crumbs
}

/// For each fully verified duplicate group, every copy except the most recently modified one (ties: the first
/// listed). Groups matched only by sampling are left for the person to pick.
func duplicateDefaultSelection(_ groups: [DuplicateGroup]) -> [String: Int] {
    var out: [String: Int] = [:]
    for group in groups where group.files.count > 1 && group.isVerified {
        var keep = 0
        for (i, f) in group.files.enumerated() where (f.modified ?? Int.min) > (group.files[keep].modified ?? Int.min) { keep = i }
        for (i, f) in group.files.enumerated() where i != keep { out[f.path] = group.sizeBytes }
    }
    return out
}

func duplicateNewestPath(_ group: DuplicateGroup) -> String? {
    var keep: DuplicateFile?
    for f in group.files where keep == nil || (f.modified ?? Int.min) > (keep!.modified ?? Int.min) { keep = f }
    return keep?.path
}

/// What the person typed into the path field, made absolute; nil when it cannot be.
func normalizeScanPath(_ input: String, home: String?) -> String? {
    var p = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !p.isEmpty else { return nil }
    if p == "~" { p = home ?? "" } else if p.hasPrefix("~/") {
        guard let home else { return nil }
        p = (home.hasSuffix("/") ? String(home.dropLast()) : home) + String(p.dropFirst())
    }
    guard p.hasPrefix("/") else { return nil }
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
    return p
}

private let deepCountFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.locale = Locale(identifier: "pt_BR")
    return f
}()

func formatCount(_ n: Int) -> String { deepCountFormatter.string(from: NSNumber(value: n)) ?? "\(n)" }

private let deepDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "pt_BR")
    f.dateFormat = "dd/MM/yy"
    return f
}()

private let deepRelativeFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.locale = Locale(identifier: "pt_BR")
    f.unitsStyle = .short
    return f
}()

private func formatUnixDate(_ seconds: Int?) -> String {
    guard let seconds, seconds > 0 else { return "—" }
    return deepDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
}

private func formatUnixRelative(_ seconds: Int?) -> String {
    guard let seconds, seconds > 0 else { return "—" }
    return deepRelativeFormatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(seconds)), relativeTo: Date())
}

private func fileSymbol(_ ext: String?) -> String {
    switch (ext ?? "").lowercased() {
    case "iso", "dmg", "img", "pkg": return "opticaldiscdrive.fill"
    case "zip", "gz", "tgz", "xz", "bz2", "7z", "rar", "tar", "zst": return "archivebox.fill"
    case "mp4", "mov", "mkv", "avi", "webm", "m4v": return "film.fill"
    case "mp3", "wav", "flac", "m4a", "aac", "ogg": return "music.note"
    case "jpg", "jpeg", "png", "heic", "gif", "tiff", "raw", "webp", "psd": return "photo.fill"
    case "safetensors", "gguf", "ckpt", "pt", "bin", "onnx": return "cpu.fill"
    case "vmdk", "qcow2", "vdi", "vhd", "vhdx": return "externaldrive.fill"
    case "log", "txt", "json", "csv": return "doc.text.fill"
    default: return "doc.fill"
    }
}

private func extOf(_ name: String) -> String? {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    return String(name[name.index(after: dot)...])
}

// MARK: - Agent client

enum DeepAgentError: Error {
    case notFound
    case unauthorized
    case scanNotReady
    case http(Int, String?)
    case transport(String)
    case decoding(String)

    var message: String {
        switch self {
        case .notFound: return "O agente não conhece este recurso. Atualize o agente."
        case .unauthorized: return "O agente recusou o token (~/.config/homelab-agent/token)."
        case .scanNotReady: return "A análise ainda não terminou."
        case .http(let code, let text): return text.map { "Agente: \($0)" } ?? "O agente respondeu HTTP \(code)."
        case .transport(let text): return "Sem conexão com o agente: \(text)"
        case .decoding: return "Resposta inesperada do agente."
        }
    }
}

struct DeepAgentClient {
    var base: URL
    var token: String?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 1800
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    func raw(_ path: String, method: String = "POST", body: [String: Any]? = nil,
             timeout: TimeInterval) async throws -> (Data, Int) {
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await Self.session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw DeepAgentError.transport((error as? URLError)?.localizedDescription ?? error.localizedDescription)
        }
    }

    func post<T: Decodable>(_ path: String, _ body: [String: Any] = [:], timeout: TimeInterval = 20,
                            as type: T.Type = T.self) async throws -> T {
        let (data, status) = try await raw(path, body: body, timeout: timeout)
        guard (200..<300).contains(status) else {
            let text = (try? JSONDecoder().decode(AgentErrorBody.self, from: data))?.error
            if status == 404 && text == nil { throw DeepAgentError.notFound }
            if status == 401 || status == 403 { throw DeepAgentError.unauthorized }
            if status == 409 && (text ?? "").lowercased().contains("not ready") { throw DeepAgentError.scanNotReady }
            throw DeepAgentError.http(status, text)
        }
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw DeepAgentError.decoding(String(describing: error))
        }
    }
}

// MARK: - Per-environment state

@MainActor
final class DeepEnvState: ObservableObject {
    enum Phase: Equatable {
        case idle, probing, ready, noToken, unauthorized
        case outdated(String?)
        case unreachable(String?)
    }

    enum Section: String, CaseIterable, Identifiable {
        case map, large, old, duplicates, apps
        var id: String { rawValue }
        var title: String {
            switch self {
            case .map: return "Mapa"
            case .large: return "Arquivos grandes"
            case .old: return "Arquivos antigos"
            case .duplicates: return "Duplicados"
            case .apps: return "Aplicativos"
            }
        }
        var icon: String {
            switch self {
            case .map: return "square.grid.3x3.square"
            case .large: return "doc.badge.ellipsis"
            case .old: return "clock.arrow.circlepath"
            case .duplicates: return "doc.on.doc.fill"
            case .apps: return "app.badge.fill"
            }
        }
        var needsScan: Bool { self != .apps }
    }

    let envID: String
    @Published var phase: Phase = .idle
    @Published var agentVersion: String?
    @Published var baseURL: URL?

    @Published var volumes: DiskVolumesResponse?
    @Published var loadingVolumes = false
    @Published var customPath = ""

    @Published var root: String?
    @Published var scan: DiskScanStatus?
    @Published var scanning = false

    @Published var section: Section = .map
    @Published var tree: DiskTreeResponse?
    @Published var largeFiles: [DiskFileRow]?
    @Published var oldFiles: [DiskFileRow]?
    @Published var olderThanDays = 180
    @Published var duplicates: DiskDuplicatesResponse?
    @Published var expandedGroups: Set<String> = []
    @Published var apps: [InstalledApp]?
    @Published var appsUnsupported = false
    @Published var expandedApps: Set<String> = []
    @Published var showSystemApps = false
    @Published var loading = false
    @Published var loadingSince: Date?

    /// Selected paths and their sizes on disk.
    @Published var selection: [String: Int] = [:]
    @Published var acting: String?
    @Published var message: (text: String, isError: Bool)?
    @Published var lastFreed: Int?

    private var token: String?
    private var pollTask: Task<Void, Never>?
    private var lastProbe: Date?
    private var sectionTask: Task<Void, Never>?

    init(envID: String) { self.envID = envID }
    deinit { pollTask?.cancel() }

    private var client: DeepAgentClient? { baseURL.map { DeepAgentClient(base: $0, token: token) } }
    var scanReady: Bool { scan?.isDone == true }
    var apiRoot: String? { scan?.root ?? root }
    var selectedBytes: Int { selection.values.reduce(0, +) }
    var busy: Bool { acting != nil }

    // MARK: Agent

    func activate(env: HostEnvironment, reportedTailscaleIP: String?, token: String?) async {
        self.token = token
        switch phase {
        case .ready:
            if volumes == nil && !loadingVolumes { await loadVolumes() }
            return
        case .probing: return
        default:
            if let lastProbe, Date().timeIntervalSince(lastProbe) < 30 { return }
        }
        await probe(env: env, reportedTailscaleIP: reportedTailscaleIP)
        if phase == .ready { await loadVolumes() }
    }

    /// The agent client when this node's agent is at least `minVersion`; nil sends callers to the SSH path.
    /// Failed or old probes are retried at most every 30 s, so an upgraded agent is picked up without a restart.
    func agentClient(env: HostEnvironment, reportedTailscaleIP: String?, token: String?,
                     minVersion: String) async -> DeepAgentClient? {
        if let token { self.token = token }
        let stale = lastProbe.map { Date().timeIntervalSince($0) > 30 } ?? true
        if phase == .probing {
            // Another caller is probing; wait for it briefly instead of starting a second probe.
            for _ in 0..<40 where phase == .probing { try? await Task.sleep(nanoseconds: 250_000_000) }
        } else if baseURL == nil || phase != .ready {
            if stale && phase != .ready { await probe(env: env, reportedTailscaleIP: reportedTailscaleIP) }
        } else if !(agentVersion.map { agentVersionAtLeast($0, minVersion) } ?? false) && stale {
            await recheckVersion()
        }
        guard let v = agentVersion, agentVersionAtLeast(v, minVersion), phase != .unauthorized else { return nil }
        return client
    }

    var transportIsPrivate: Bool { agentTransportIsPrivate(baseURL) }

    private func recheckVersion() async {
        guard let client else { return }
        lastProbe = Date()
        guard let (data, status) = try? await client.raw("api/v1/health", method: "GET", timeout: 5), status == 200,
              let health = try? JSONDecoder().decode(AgentHealthInfo.self, from: data) else { return }
        agentVersion = health.version
        if let v = health.version, agentVersionAtLeast(v, deepAnalysisMinAgentVersion) { phase = .ready }
    }

    func retry(env: HostEnvironment, reportedTailscaleIP: String?, token: String?) async {
        phase = .idle
        baseURL = nil
        lastProbe = nil
        await activate(env: env, reportedTailscaleIP: reportedTailscaleIP, token: token)
    }

    private func probe(env: HostEnvironment, reportedTailscaleIP: String?) async {
        guard let token else { phase = .noToken; return }
        phase = .probing
        defer { lastProbe = Date() }
        var hosts = agentHostCandidates(env, reportedTailscaleIP: reportedTailscaleIP)
        if !env.isLocalMac {
            for target in env.sshTargets where !target.contains("@") && !target.contains(".") {
                if let resolved = await sshConfigHostName(target), !hosts.contains(resolved) { hosts.append(resolved) }
            }
        }
        // All candidates at once; the first agent to answer wins (a relayed tailnet path can take seconds).
        typealias Answer = (base: URL, status: Int, data: Data)
        let answer: Answer? = await withTaskGroup(of: Answer?.self) { group in
            for host in hosts {
                guard let base = URL(string: "http://\(host):7420") else { continue }
                group.addTask {
                    let client = DeepAgentClient(base: base, token: token)
                    guard let (data, status) = try? await client.raw("api/v1/health", method: "GET", timeout: 6) else { return nil }
                    return (base, status, data)
                }
            }
            for await result in group {
                if let result { group.cancelAll(); return result }
            }
            return nil
        }
        guard let answer else {
            phase = .unreachable("Tentado: " + hosts.joined(separator: ", "))
            return
        }
        baseURL = answer.base
        if answer.status == 401 || answer.status == 403 { phase = .unauthorized; return }
        if answer.status == 404 { agentVersion = nil; phase = .outdated(nil); return }
        let health = try? JSONDecoder().decode(AgentHealthInfo.self, from: answer.data)
        agentVersion = health?.version
        if let v = health?.version, agentVersionAtLeast(v, deepAnalysisMinAgentVersion) {
            phase = .ready
        } else {
            phase = .outdated(health?.version)
        }
    }

    private func fail(_ error: Error) {
        guard let error = error as? DeepAgentError else {
            message = (error.localizedDescription, true); return
        }
        switch error {
        case .notFound: phase = .outdated(agentVersion)
        case .unauthorized: phase = .unauthorized
        default: message = (error.message, true)
        }
    }

    func loadVolumes() async {
        guard let client, !loadingVolumes else { return }
        loadingVolumes = true
        defer { loadingVolumes = false }
        do {
            let result: DiskVolumesResponse = try await client.post("api/v1/disk/volumes", [:], timeout: 15)
            volumes = result
        } catch { fail(error) }
    }

    // MARK: Scan

    func startScan(path: String, refresh: Bool) {
        guard client != nil else { return }
        pollTask?.cancel()
        if root != path || refresh { clearResults() }
        root = path
        scan = nil
        scanning = true
        message = nil
        pollTask = Task { [weak self] in await self?.pollScan(path: path, refresh: refresh) }
    }

    func scanCustomPath() {
        guard let path = normalizeScanPath(customPath, home: volumes?.home) else {
            message = ("Informe um caminho absoluto, como /Users/nome ou ~/Downloads.", true)
            return
        }
        customPath = path
        startScan(path: path, refresh: false)
    }

    func rescan() {
        guard let root else { return }
        startScan(path: root, refresh: true)
    }

    private func clearResults() {
        tree = nil; largeFiles = nil; oldFiles = nil; duplicates = nil
        expandedGroups = []; selection = [:]; lastFreed = nil
    }

    private func pollScan(path: String, refresh: Bool) async {
        var refreshFlag = refresh
        while !Task.isCancelled {
            guard let client else { scanning = false; return }
            do {
                let status: DiskScanStatus = try await client.post("api/v1/disk/scan",
                                                                   ["path": path, "refresh": refreshFlag], timeout: 15)
                refreshFlag = false
                guard !Task.isCancelled, root == path else { return }
                scan = status
                if status.isDone {
                    scanning = false
                    await loadSection(force: true)
                    return
                }
                if status.status == "error" {
                    scanning = false
                    message = ("Falha na análise: \(status.error ?? "erro desconhecido")", true)
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                scanning = false
                fail(error)
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    // MARK: Sections

    func selectSection(_ next: Section) {
        guard next != section else { return }
        section = next
        selection = [:]
        if next == .duplicates, let duplicates { selection = duplicateDefaultSelection(duplicates.groups) }
        sectionTask = Task { await loadSection(force: false) }
    }

    func setOlderThan(_ days: Int) {
        guard days != olderThanDays else { return }
        olderThanDays = days
        oldFiles = nil
        selection = [:]
        sectionTask = Task { await loadSection(force: true) }
    }

    /// Stops a slow list (duplicates on a big tree can take minutes); the scan itself keeps its cache.
    func cancelLoading() {
        sectionTask?.cancel()
        if !scanning { pollTask?.cancel() }
    }

    func loadSection(force: Bool) async {
        guard let client else { return }
        if section.needsScan && !scanReady { return }
        guard !loading else { return }
        let target = section
        let root = apiRoot ?? ""
        loading = true
        loadingSince = Date()
        defer { loading = false; loadingSince = nil }
        do {
            switch target {
            case .map:
                guard force || tree == nil else { return }
                try await fetchTree(path: tree?.path, client: client)
            case .large:
                guard force || largeFiles == nil else { return }
                let r: DiskFilesResponse = try await client.post("api/v1/disk/large-files",
                                                                 ["root": root, "minBytes": 104_857_600, "limit": 200], timeout: 30)
                guard apiRoot == root else { return }
                largeFiles = r.files
            case .old:
                guard force || oldFiles == nil else { return }
                let r: DiskFilesResponse = try await client.post("api/v1/disk/old-files",
                                                                 ["root": root, "olderThanDays": olderThanDays,
                                                                  "minBytes": 10_485_760, "limit": 200], timeout: 30)
                guard apiRoot == root else { return }
                oldFiles = r.files
            case .duplicates:
                guard force || duplicates == nil else { return }
                let r: DiskDuplicatesResponse = try await client.post("api/v1/disk/duplicates",
                                                                      ["root": root, "minBytes": 1_048_576, "limit": 100],
                                                                      timeout: 900)   // 3–8 min measured on a 600 GB home
                guard apiRoot == root else { return }
                duplicates = r
                if section == .duplicates { selection = duplicateDefaultSelection(r.groups) }
            case .apps:
                guard force || apps == nil else { return }
                let r: AppsListResponse = try await client.post("api/v1/apps/list", [:], timeout: 60)
                apps = r.apps.sorted { $0.totalBytes > $1.totalBytes }
                appsUnsupported = r.unsupported == true
            }
        } catch DeepAgentError.scanNotReady {
            if let r = self.root { startScan(path: r, refresh: false) }
        } catch is CancellationError {
            message = ("\(target.title): busca cancelada.", false)
        } catch { fail(error) }
    }

    private func fetchTree(path: String?, client: DeepAgentClient) async throws {
        guard let root = apiRoot else { return }
        var body: [String: Any] = ["root": root, "limit": 60]
        if let path { body["path"] = path }
        let r: DiskTreeResponse = try await client.post("api/v1/disk/tree", body, timeout: 20)
        guard apiRoot == root else { return }
        tree = r
    }

    func openTree(_ path: String?) {
        guard let client, !loading else { return }
        selection = [:]
        loading = true
        Task {
            defer { loading = false }
            do { try await fetchTree(path: path, client: client) }
            catch DeepAgentError.scanNotReady { if let r = root { startScan(path: r, refresh: false) } }
            catch { fail(error) }
        }
    }

    // MARK: Selection & actions

    func toggle(_ path: String, bytes: Int) {
        if selection[path] != nil { selection[path] = nil } else { selection[path] = bytes }
    }

    func trashSelected() async {
        guard let client, !selection.isEmpty, acting == nil else { return }
        let paths = selection.keys.sorted()
        acting = "Movendo \(paths.count) item(ns) para a Lixeira"
        defer { acting = nil }
        do {
            let r: FSDeleteResponse = try await client.post("api/v1/fs/delete", ["paths": paths, "mode": "trash"], timeout: 120)
            let results = r.results ?? []
            let failed = results.filter { !$0.ok }
            let freed = r.freedBytes ?? results.filter(\.ok).compactMap(\.sizeBytes).reduce(0, +)
            lastFreed = freed
            selection = [:]
            if failed.isEmpty && r.ok {
                message = ("\(formatBytes(freed)) liberados · \(paths.count - failed.count) item(ns) na Lixeira", false)
            } else {
                let first = failed.first.map { ($0.path as NSString).lastPathComponent + ": " + ($0.error ?? "recusado") } ?? (r.error ?? "")
                message = ("\(formatBytes(freed)) liberados · \(failed.count) falha(s) — \(first)", true)
            }
            // Other lists may still show what was removed.
            if section != .large { largeFiles = nil }
            if section != .old { oldFiles = nil }
            if section != .duplicates { duplicates = nil }
            if section != .map { tree = nil }
            await loadSection(force: true)
            await loadVolumes()
        } catch { fail(error) }
    }

    func uninstall(_ app: InstalledApp) async {
        guard let client, acting == nil, !app.isSystem else { return }
        acting = "Desinstalando \(app.name)"
        defer { acting = nil }
        do {
            let r: FSDeleteResponse = try await client.post("api/v1/apps/uninstall",
                                                            ["path": app.path, "includeLeftovers": true], timeout: 120)
            let freed = r.freedBytes ?? (r.results ?? []).filter(\.ok).compactMap(\.sizeBytes).reduce(0, +)
            lastFreed = freed
            let failed = (r.results ?? []).filter { !$0.ok }
            message = failed.isEmpty && r.ok
                ? ("\(app.name) foi para a Lixeira · \(formatBytes(freed)) liberados", false)
                : ("\(app.name): \(failed.count) item(ns) não removido(s) · \(formatBytes(freed)) liberados", true)
            expandedApps.remove(app.id)
            await loadSection(force: true)
            await loadVolumes()
        } catch DeepAgentError.http(_, let text) where (text ?? "").lowercased().contains("running") {
            message = ("Feche o \(app.name) antes de desinstalar.", true)
        } catch { fail(error) }
    }
}

/// Holds one state per environment so switching environments never mixes results.
@MainActor
final class DeepAnalysisCenter {
    private var states: [String: DeepEnvState] = [:]
    func state(for envID: String) -> DeepEnvState {
        if let s = states[envID] { return s }
        let s = DeepEnvState(envID: envID)
        states[envID] = s
        return s
    }
}

// MARK: - Views

private let mapPalette: [Color] = [Neon.cyan, Neon.violet, Neon.green, Neon.amber, Neon.red,
                                   Color(red: 0.35, green: 0.68, blue: 1.0), Color(red: 0.25, green: 0.90, blue: 0.82),
                                   Color(red: 0.95, green: 0.55, blue: 0.85)]

struct DeepAnalysisTab: View {
    var env: HostEnvironment
    var reportedTailscaleIP: String?
    /// Read only when the agent is contacted, not on every render.
    var token: () -> String?
    var center: DeepAnalysisCenter
    var theme: Theme
    var width: CGFloat

    var body: some View {
        DeepAnalysisPanel(env: env, reportedTailscaleIP: reportedTailscaleIP, token: token,
                          state: center.state(for: env.id), theme: theme, width: width)
            .id(env.id)
    }
}

private struct DeepAnalysisPanel: View {
    var env: HostEnvironment
    var reportedTailscaleIP: String?
    var token: () -> String?
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var width: CGFloat

    var body: some View {
        Group {
            switch state.phase {
            case .ready: readyContent
            case .idle, .probing:
                DeepEmptyState(icon: "antenna.radiowaves.left.and.right", color: theme.accent, title: "Procurando o agente…",
                               text: "Conectando ao agente de \(env.name) na porta 7420.", busy: true)
            case .outdated(let version):
                DeepEmptyState(icon: "arrow.down.circle.fill", color: Neon.amber, title: "Atualize o agente",
                               text: "A Análise Profunda precisa do homelab-agent \(deepAnalysisMinAgentVersion) ou mais novo"
                                   + (version.map { " (este nó tem a \($0))." } ?? ".")
                                   + " Atualize o agente em \(env.name) e tente de novo.",
                               actionTitle: "Verificar novamente") { retry() }
            case .unreachable(let detail):
                DeepEmptyState(icon: "bolt.horizontal.circle", color: Neon.amber, title: "Agente indisponível",
                               text: "Não foi possível falar com o agente de \(env.name) em :7420."
                                   + (detail.map { "\n\($0)" } ?? ""),
                               actionTitle: "Tentar novamente") { retry() }
            case .noToken:
                DeepEmptyState(icon: "key.slash", color: Neon.amber, title: "Token do agente ausente",
                               text: "Crie ~/.config/homelab-agent/token neste Mac com o token do homelab-agent.",
                               actionTitle: "Tentar novamente") { retry() }
            case .unauthorized:
                DeepEmptyState(icon: "lock.trianglebadge.exclamationmark", color: Neon.red, title: "Token recusado",
                               text: "O agente de \(env.name) não aceitou o token de ~/.config/homelab-agent/token.",
                               actionTitle: "Tentar novamente") { retry() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await state.activate(env: env, reportedTailscaleIP: reportedTailscaleIP, token: token()) }
    }

    private func retry() {
        Task { await state.retry(env: env, reportedTailscaleIP: reportedTailscaleIP, token: token()) }
    }

    private var sections: [DeepEnvState.Section] {
        DeepEnvState.Section.allCases.filter { $0 != .apps || env.isLocalMac }
    }

    @ViewBuilder private var readyContent: some View {
        if width >= 900 {
            HStack(alignment: .top, spacing: 14) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        DeepVolumesCard(state: state, theme: theme, compact: false)
                        DeepScanCard(state: state, theme: theme, compact: false)
                    }
                }
                .frame(width: min(max(width * 0.3, 260), 340))
                mainColumn
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                DeepScanCard(state: state, theme: theme, compact: true)
                mainColumn
            }
        }
    }

    private var mainColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    PillTabs(items: sections,
                             selection: Binding(get: { state.section }, set: { state.selectSection($0) }),
                             title: \.title, icon: \.icon, accent: theme.accent)
                }
                if state.section == .old {
                    Picker("Idade", selection: Binding(get: { state.olderThanDays }, set: { state.setOlderThan($0) })) {
                        Text("90 dias").tag(90)
                        Text("180 dias").tag(180)
                        Text("1 ano").tag(365)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 210)
                    .disabled(state.loading)
                }
            }
            DeepMessageStrip(state: state, theme: theme)
            sectionBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .pane(14)
            if !state.selection.isEmpty {
                DeepSelectionBar(state: state, envName: env.name, isLocal: env.isLocalMac, isMac: env.isMac)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var sectionBody: some View {
        if state.section.needsScan && !state.scanReady {
            DeepScanPrompt(state: state, theme: theme)
        } else {
            switch state.section {
            case .map: DeepMapView(state: state, theme: theme, isLocal: env.isLocalMac, compact: width < 640)
            case .large:
                DeepFileList(state: state, rows: state.largeFiles, theme: theme, isLocal: env.isLocalMac, compact: width < 640,
                             emptyText: "Nenhum arquivo com 100 MB ou mais nesta pasta.", relative: false)
            case .old:
                DeepFileList(state: state, rows: state.oldFiles, theme: theme, isLocal: env.isLocalMac, compact: width < 640,
                             emptyText: "Nenhum arquivo de 10 MB ou mais sem uso há \(state.olderThanDays) dias.", relative: true)
            case .duplicates: DeepDuplicatesView(state: state, theme: theme, isLocal: env.isLocalMac, compact: width < 640)
            case .apps: DeepAppsView(state: state, theme: theme, compact: width < 640)
            }
        }
    }
}

private struct DeepEmptyState: View {
    var icon: String
    var color: Color
    var title: String
    var text: String
    var busy = false
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            if busy {
                ProgressView().controlSize(.regular)
            } else {
                Image(systemName: icon).font(.system(size: 34, weight: .semibold)).foregroundStyle(color)
            }
            Text(title).font(.system(size: 17, weight: .bold, design: .rounded))
            Text(text)
                .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.68))
                .multilineTextAlignment(.center).frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(GlassButtonStyle())
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pane(16)
    }
}

private struct DeepMessageStrip: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme

    var body: some View {
        if state.message != nil || state.acting != nil || state.loading {
            HStack(spacing: 10) {
                if let acting = state.acting {
                    ProgressView().controlSize(.small)
                    Text(acting + "…").font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent).lineLimit(1)
                } else if state.loading {
                    ProgressView().controlSize(.small)
                    Text(state.section == .duplicates ? "Comparando conteúdo dos arquivos (pastas grandes levam alguns minutos)…" : "Carregando…")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                    if let since = state.loadingSince {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(formatDurationMs(Int(context.date.timeIntervalSince(since) * 1000)))
                                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.white.opacity(0.55)).fixedSize()
                        }
                    }
                    if state.section == .duplicates {
                        Button("Cancelar") { state.cancelLoading() }.buttonStyle(GlassButtonStyle())
                    }
                }
                if let message = state.message {
                    Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(message.isError ? Neon.amber : Neon.green)
                        .lineLimit(1).truncationMode(.tail).help(message.text)
                }
                Spacer(minLength: 4)
                if state.message != nil && state.acting == nil {
                    Button { state.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                        .help("Dispensar aviso")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.24)))
        }
    }
}

// MARK: Volumes & scan

private struct DeepVolumesCard: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(title: "Volumes", detail: state.volumes.map { "\($0.volumes.count)" } ?? "")
                Spacer()
                if state.loadingVolumes { ProgressView().controlSize(.small) }
            }
            if let volumes = state.volumes?.volumes, !volumes.isEmpty {
                ForEach(volumes) { DeepVolumeRow(volume: $0, theme: theme) }
            } else if !state.loadingVolumes {
                Text("Nenhum volume informado.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
            }
        }
        .pane(14)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct DeepVolumeRow: View {
    var volume: DiskVolume
    var theme: Theme

    var body: some View {
        let fraction = volume.usedFraction
        let color = fraction >= 0.9 ? Neon.red : (fraction >= 0.75 ? Neon.amber : theme.accent)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "internaldrive.fill").font(.system(size: 11)).foregroundStyle(color)
                Text(volume.mount).font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                if let fs = volume.fs { Text(fs).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)) }
                Spacer(minLength: 4)
                Text("\(Int((fraction * 100).rounded()))%").font(.system(size: 11, weight: .bold)).monospacedDigit()
                    .foregroundStyle(color)
            }
            MeterBar(fraction: fraction, color: color)
            Text("\(formatBytes(volume.freeBytes)) livres de \(formatBytes(volume.totalBytes))")
                .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DeepScanCard: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var compact: Bool

    private var roots: [DiskSuggestedRoot] { state.volumes?.suggestedRoots ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(title: "Analisar pasta", detail: state.root ?? "")
                Spacer()
                if state.root != nil {
                    Button { state.rescan() } label: { Label("Reanalisar", systemImage: "arrow.clockwise") }
                        .buttonStyle(GlassButtonStyle())
                        .disabled(state.scanning || state.busy)
                        .help("Descarta o cache e analisa de novo")
                }
            }
            if compact {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.volumes?.volumes ?? []) { v in
                            Chip(text: "\(v.mount) · \(formatBytes(v.freeBytes)) livres",
                                 color: v.usedFraction >= 0.9 ? Neon.red : (v.usedFraction >= 0.75 ? Neon.amber : Neon.green))
                        }
                        ForEach(roots) { rootButton($0) }
                    }
                }
            } else {
                VStack(spacing: 6) { ForEach(roots) { rootButton($0).frame(maxWidth: .infinity, alignment: .leading) } }
            }
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
                    TextField("Caminho, ex: ~/Downloads", text: $state.customPath)
                        .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .onSubmit { state.scanCustomPath() }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.25)))
                Button("Analisar") { state.scanCustomPath() }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(state.customPath.trimmingCharacters(in: .whitespaces).isEmpty || state.busy)
            }
            if let scan = state.scan ?? (state.scanning ? DiskScanStatus(root: state.root ?? "", status: "scanning") : nil) {
                DeepScanProgressView(scan: scan, scanning: state.scanning, theme: theme, compact: compact)
            }
        }
        .pane(14)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rootButton(_ root: DiskSuggestedRoot) -> some View {
        let active = state.root == root.path
        return Button { state.startScan(path: root.path, refresh: false) } label: {
            HStack(spacing: 6) {
                Image(systemName: root.path == "/" ? "internaldrive" : "house.fill").font(.system(size: 11))
                Text(root.label).lineLimit(1)
                if !compact {
                    Spacer(minLength: 4)
                    Text(root.path).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .foregroundStyle(active ? theme.accent : Color.white.opacity(0.9))
        }
        .buttonStyle(GlassButtonStyle(shape: 10))
        .disabled(state.busy)
        .help("Analisar \(root.path)")
    }
}

private struct DeepScanProgressView: View {
    var scan: DiskScanStatus
    var scanning: Bool
    var theme: Theme
    var compact: Bool

    var body: some View {
        let p = scan.progress
        let stats: [(String, String)] = [
            ("Arquivos", p.map { formatCount($0.files) } ?? "…"),
            ("Pastas", p.map { formatCount($0.dirs) } ?? "…"),
            ("Tamanho", p.map { formatBytes($0.bytes) } ?? "…"),
            ("Tempo", p.map { formatDurationMs($0.elapsedMs) } ?? "…"),
        ]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if scanning {
                    ProgressView().controlSize(.small)
                    Text("Analisando…").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(theme.accent)
                } else if scan.isDone {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Neon.green).font(.system(size: 11))
                    Text(scan.finishedAt.map { "Concluída " + formatUnixRelative($0) } ?? "Concluída")
                        .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Neon.green)
                } else if scan.status == "error" {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Neon.amber).font(.system(size: 11))
                    Text(scan.error ?? "Falhou").font(.system(size: 11.5)).foregroundStyle(Neon.amber).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let errors = p?.errors, errors > 0 {
                    Text("\(formatCount(errors)) sem acesso").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5))
                        .help("Itens que o agente não conseguiu ler (permissão)")
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: compact ? 4 : 2),
                      alignment: .leading, spacing: 6) {
                ForEach(stats, id: \.0) { stat in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(stat.0).font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                        Text(stat.1).font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.18)))
    }
}

private struct DeepScanPrompt: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme

    var body: some View {
        VStack(spacing: 12) {
            if state.scanning {
                ProgressView().controlSize(.regular)
                Text("Analisando \(state.root ?? "")…").font(.system(size: 14, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                if let p = state.scan?.progress {
                    Text("\(formatCount(p.files)) arquivos · \(formatBytes(p.bytes)) · \(formatDurationMs(p.elapsedMs))")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.white.opacity(0.65))
                }
            } else {
                Image(systemName: "chart.bar.doc.horizontal.fill").font(.system(size: 32)).foregroundStyle(theme.accent)
                Text("Escolha uma pasta para analisar").font(.system(size: 15, weight: .bold, design: .rounded))
                Text("O agente mede o espaço ocupado em disco, sem seguir links nem sair do volume.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.62)).multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    ForEach(state.volumes?.suggestedRoots ?? []) { root in
                        Button(root.label) { state.startScan(path: root.path, refresh: false) }
                            .buttonStyle(GlassButtonStyle())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Map

private struct DeepMapView: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var isLocal: Bool
    var compact: Bool

    var body: some View {
        if let tree = state.tree {
            let children = tree.children
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button { state.openTree(tree.parent) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(GlassButtonStyle())
                        .disabled(tree.parent == nil || tree.path == tree.root || state.loading)
                        .help("Voltar para a pasta acima")
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 2) {
                                let crumbs = diskBreadcrumbs(root: tree.root, path: tree.path)
                                ForEach(Array(crumbs.enumerated()), id: \.element.path) { index, crumb in
                                    if index > 0 {
                                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                                            .foregroundStyle(.white.opacity(0.35))
                                    }
                                    Button(crumb.name) { state.openTree(crumb.path) }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 12, weight: index == crumbs.count - 1 ? .bold : .medium))
                                        .foregroundStyle(index == crumbs.count - 1 ? theme.accent : Color.white.opacity(0.75))
                                        .padding(.horizontal, 5).padding(.vertical, 3)
                                        .id(crumb.path)
                                        .disabled(state.loading)
                                }
                            }
                        }
                        .onAppear { proxy.scrollTo(tree.path, anchor: .trailing) }
                        .onChange(of: tree.path) { proxy.scrollTo(tree.path, anchor: .trailing) }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(formatBytes(tree.sizeBytes)).font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                        if let files = tree.files {
                            Text("\(formatCount(files)) arquivos").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                        }
                    }
                    .fixedSize()
                }
                DeepStackedBar(children: children)
                if children.isEmpty {
                    Text("Pasta vazia.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(children.enumerated()), id: \.element.id) { index, node in
                                DeepMapRow(node: node, color: mapPalette[index % mapPalette.count],
                                           selected: node.path.map { state.selection[$0] != nil } ?? false,
                                           isLocal: isLocal, compact: compact, disabled: state.busy,
                                           onToggle: { if let p = node.path { state.toggle(p, bytes: node.sizeBytes) } },
                                           onOpen: { if node.isDir, let p = node.path { state.openTree(p) } })
                            }
                        }
                        .padding(.trailing, 2)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Montando o mapa do disco…").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One bar split by share, so the biggest children read at a glance at any width.
private struct DeepStackedBar: View {
    var children: [DiskTreeNode]

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(Array(children.prefix(12).enumerated()), id: \.element.id) { index, node in
                    let share = max(0, min(1, node.share ?? 0))
                    if share * geo.size.width >= 2 {
                        Rectangle()
                            .fill(node.isOther ? Color.white.opacity(0.25) : mapPalette[index % mapPalette.count])
                            .frame(width: max(1, share * geo.size.width - 1))
                            .help("\(node.name) · \(formatBytes(node.sizeBytes))")
                    }
                }
                Spacer(minLength: 0)
            }
            .background(Color.white.opacity(0.08))
            .clipShape(Capsule())
        }
        .frame(height: 12)
        .accessibilityHidden(true)
    }
}

private struct DeepCheckbox: View {
    var selected: Bool
    var enabled: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(selected ? Neon.cyan : Color.white.opacity(enabled ? 0.4 : 0.12))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(selected ? "Desmarcar" : "Selecionar")
    }
}

private func revealInFinder(_ paths: [String]) {
    let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    NSWorkspace.shared.activateFileViewerSelecting(urls)
}

private func copyPath(_ path: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(path, forType: .string)
}

private struct DeepMapRow: View {
    var node: DiskTreeNode
    var color: Color
    var selected: Bool
    var isLocal: Bool
    var compact: Bool
    var disabled: Bool
    var onToggle: () -> Void
    var onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            DeepCheckbox(selected: selected, enabled: !node.isOther && !disabled, action: onToggle)
            Button { node.isDir ? onOpen() : onToggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: node.isOther ? "ellipsis.circle.fill" : (node.isDir ? "folder.fill" : fileSymbol(extOf(node.name))))
                        .font(.system(size: 14)).foregroundStyle(node.isOther ? Color.white.opacity(0.4) : color)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(node.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
                                .lineLimit(1).truncationMode(.middle)
                            if node.isDir, let files = node.files, !compact {
                                Text("\(formatCount(files)) arq.").font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                            }
                        }
                        MeterBar(fraction: node.share ?? 0, color: node.isOther ? Color.white.opacity(0.3) : color)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(formatBytes(node.sizeBytes)).font(.system(size: 12.5, weight: .bold, design: .rounded)).monospacedDigit()
                        Text(String(format: "%.1f%%", (node.share ?? 0) * 100))
                            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.white.opacity(0.5))
                    }
                    .frame(minWidth: 70, alignment: .trailing)
                    if !compact {
                        Text(formatUnixDate(node.modified)).font(.system(size: 10.5)).monospacedDigit()
                            .foregroundStyle(.white.opacity(0.45)).frame(width: 56, alignment: .trailing)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(node.isDir ? (hovering ? 0.9 : 0.4) : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(node.isOther)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(selected ? Neon.cyan.opacity(0.12) : Color.white.opacity(hovering ? 0.08 : 0.025)))
        .onHover { hovering = $0 }
        .help(node.path ?? node.name)
        .contextMenu {
            if let path = node.path {
                if node.isDir { Button("Abrir no mapa", action: onOpen) }
                Button(selected ? "Desmarcar" : "Selecionar", action: onToggle)
                if isLocal { Button("Mostrar no Finder") { revealInFinder([path]) } }
                Button("Copiar caminho") { copyPath(path) }
            }
        }
    }
}

// MARK: Large / old files

private struct DeepFileList: View {
    @ObservedObject var state: DeepEnvState
    var rows: [DiskFileRow]?
    var theme: Theme
    var isLocal: Bool
    var compact: Bool
    var emptyText: String
    var relative: Bool

    var body: some View {
        if let rows {
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 28)).foregroundStyle(Neon.green)
                    Text(emptyText).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65)).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let total = rows.reduce(0) { $0 + $1.sizeBytes }
                let maxSize = max(1, rows.map(\.sizeBytes).max() ?? 1)
                let allSelected = rows.allSatisfy { state.selection[$0.path] != nil }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        CardTitle(title: "\(rows.count) arquivos", detail: formatBytes(total))
                        Spacer()
                        Button(allSelected ? "Desmarcar tudo" : "Selecionar tudo") {
                            if allSelected { state.selection = [:] }
                            else { state.selection = Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0.sizeBytes) }) }
                        }
                        .buttonStyle(GlassButtonStyle())
                        .disabled(state.busy)
                    }
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(rows) { row in
                                DeepFileRowView(row: row, fraction: Double(row.sizeBytes) / Double(maxSize),
                                                selected: state.selection[row.path] != nil, theme: theme,
                                                isLocal: isLocal, compact: compact, relative: relative, disabled: state.busy) {
                                    state.toggle(row.path, bytes: row.sizeBytes)
                                }
                            }
                        }
                        .padding(.trailing, 2)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Procurando arquivos…").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct DeepFileRowView: View {
    var row: DiskFileRow
    var fraction: Double
    var selected: Bool
    var theme: Theme
    var isLocal: Bool
    var compact: Bool
    var relative: Bool
    var disabled: Bool
    var onToggle: () -> Void
    @State private var hovering = false

    var body: some View {
        let lastUse = relative ? max(row.accessed ?? 0, row.modified ?? 0) : (row.modified ?? 0)
        Button(action: onToggle) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(selected ? Neon.cyan : Color.white.opacity(0.4))
                Image(systemName: fileSymbol(row.ext ?? extOf(row.name))).font(.system(size: 14))
                    .foregroundStyle(theme.accent).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
                        .lineLimit(1).truncationMode(.middle)
                    Text((row.path as NSString).deletingLastPathComponent)
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1).truncationMode(.middle)
                    MeterBar(fraction: fraction, color: theme.accent.opacity(0.85))
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(formatBytes(row.sizeBytes)).font(.system(size: 12.5, weight: .bold, design: .rounded)).monospacedDigit()
                    Text(relative ? formatUnixRelative(lastUse) : formatUnixDate(lastUse))
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                .frame(minWidth: compact ? 64 : 84, alignment: .trailing)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Neon.cyan.opacity(0.12) : Color.white.opacity(hovering ? 0.08 : 0.025)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(row.path)
        .contextMenu {
            Button(selected ? "Desmarcar" : "Selecionar", action: onToggle)
            if isLocal { Button("Mostrar no Finder") { revealInFinder([row.path]) } }
            Button("Copiar caminho") { copyPath(row.path) }
        }
    }
}

// MARK: Duplicates

private struct DeepDuplicatesView: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var isLocal: Bool
    var compact: Bool

    var body: some View {
        if let dups = state.duplicates {
            if dups.groups.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 28)).foregroundStyle(Neon.green)
                    Text("Nenhum arquivo duplicado de 1 MB ou mais.").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        CardTitle(title: "\(formatBytes(dups.wastedBytes)) em cópias",
                                  detail: "\(dups.groups.count) grupos" + (dups.hashedFiles.map { " · \(formatCount($0)) comparados" } ?? ""))
                        Spacer()
                        Button("Selecionar cópias") { state.selection = duplicateDefaultSelection(dups.groups) }
                            .buttonStyle(GlassButtonStyle()).disabled(state.busy)
                            .help("Seleciona tudo, menos o arquivo mais recente de cada grupo confirmado (prováveis duplicatas ficam de fora)")
                        if !compact {
                            Button(state.expandedGroups.count == dups.groups.count ? "Recolher" : "Expandir") {
                                state.expandedGroups = state.expandedGroups.count == dups.groups.count ? [] : Set(dups.groups.map(\.id))
                            }
                            .buttonStyle(GlassButtonStyle())
                        }
                    }
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(dups.groups) { group in
                                DeepDuplicateGroupView(group: group, state: state, theme: theme, isLocal: isLocal,
                                                       expanded: state.expandedGroups.contains(group.id))
                            }
                        }
                        .padding(.trailing, 2)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Comparando conteúdo dos arquivos…").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct DeepDuplicateGroupView: View {
    var group: DuplicateGroup
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var isLocal: Bool
    var expanded: Bool

    var body: some View {
        let newest = duplicateNewestPath(group)
        let selectedHere = group.files.filter { state.selection[$0.path] != nil }.count
        let name = group.files.first.map { ($0.path as NSString).lastPathComponent } ?? group.hash
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if expanded { state.expandedGroups.remove(group.id) } else { state.expandedGroups.insert(group.id) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6)).frame(width: 14)
                    Image(systemName: fileSymbol(extOf(name))).font(.system(size: 14)).foregroundStyle(theme.accent).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(name).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                            if !group.isVerified {
                                Text("provável duplicata").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Neon.amber)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Neon.amber.opacity(0.16))).fixedSize()
                                    .help("Arquivo acima de 1 GB comparado por amostragem (início, meio e fim), não por leitura completa. Confira antes de apagar.")
                            }
                        }
                        Text("\(group.count) cópias × \(formatBytes(group.sizeBytes))"
                             + (selectedHere > 0 ? " · \(selectedHere) selecionada(s)" : ""))
                            .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(formatBytes(group.wastedBytes)).font(.system(size: 12.5, weight: .bold, design: .rounded)).monospacedDigit()
                        Text("desperdiçados").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(spacing: 2) {
                    ForEach(group.files) { file in
                        let selected = state.selection[file.path] != nil
                        HStack(spacing: 8) {
                            DeepCheckbox(selected: selected, enabled: !state.busy) { state.toggle(file.path, bytes: group.sizeBytes) }
                            Text(file.path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1).truncationMode(.middle).help(file.path)
                            if file.path == newest {
                                Text("mais recente").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Neon.green)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Neon.green.opacity(0.16)))
                                    .fixedSize()
                            }
                            Spacer(minLength: 4)
                            Text(formatUnixDate(file.modified)).font(.system(size: 10.5)).monospacedDigit()
                                .foregroundStyle(.white.opacity(0.5)).fixedSize()
                        }
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .contextMenu {
                            if isLocal { Button("Mostrar no Finder") { revealInFinder([file.path]) } }
                            Button("Copiar caminho") { copyPath(file.path) }
                        }
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(expanded ? 0.06 : 0.025)))
    }
}

// MARK: Apps (this Mac)

private struct DeepAppsView: View {
    @ObservedObject var state: DeepEnvState
    var theme: Theme
    var compact: Bool

    var body: some View {
        if let apps = state.apps {
            let visible = apps.filter { state.showSystemApps || !$0.isSystem }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    CardTitle(title: "\(visible.count) aplicativos",
                              detail: formatBytes(visible.reduce(0) { $0 + $1.totalBytes }))
                    Spacer()
                    Toggle("Apps do sistema", isOn: $state.showSystemApps).toggleStyle(.switch).controlSize(.mini)
                        .font(.system(size: 11.5))
                    Button { Task { await state.loadSection(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(GlassButtonStyle()).disabled(state.loading || state.busy).help("Recarregar lista")
                }
                if state.appsUnsupported || visible.isEmpty {
                    Text(state.appsUnsupported ? "Este nó não oferece a lista de aplicativos." : "Nenhum aplicativo encontrado.")
                        .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(visible) { app in
                                DeepAppRow(app: app, theme: theme, compact: compact, expanded: state.expandedApps.contains(app.id),
                                           disabled: state.busy,
                                           onExpand: {
                                               if state.expandedApps.contains(app.id) { state.expandedApps.remove(app.id) }
                                               else { state.expandedApps.insert(app.id) }
                                           },
                                           onUninstall: { confirmUninstall(app) })
                            }
                        }
                        .padding(.trailing, 2)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Medindo aplicativos e resíduos…").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func confirmUninstall(_ app: InstalledApp) {
        let count = app.leftovers?.count ?? 0
        let leftovers = count > 0 ? " e \(count) resíduo(s) (\(formatBytes(app.leftoverBytes)))" : ""
        if confirmAlert("Desinstalar \(app.name)?",
                        "Move \((app.path as NSString).lastPathComponent)\(leftovers) para a Lixeira. Total: \(formatBytes(app.totalBytes)). O app precisa estar fechado.",
                        button: "Desinstalar") {
            Task { await state.uninstall(app) }
        }
    }
}

private struct DeepAppRow: View {
    var app: InstalledApp
    var theme: Theme
    var compact: Bool
    var expanded: Bool
    var disabled: Bool
    var onExpand: () -> Void
    var onUninstall: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button(action: onExpand) {
                    HStack(spacing: 10) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity((app.leftovers ?? []).isEmpty ? 0.15 : 0.6)).frame(width: 14)
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(app.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                if let version = app.version {
                                    Text(version).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                                }
                                if app.isSystem {
                                    Text("Sistema").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.white.opacity(0.12)))
                                }
                            }
                            Text(app.bundleId ?? app.path).font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.45)).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        if !compact {
                            sizeColumn("App", app.sizeBytes, color: .white)
                            sizeColumn("Resíduos", app.leftoverBytes, color: app.leftoverBytes > 0 ? Neon.amber : .white.opacity(0.5))
                        }
                        sizeColumn("Total", app.totalBytes, color: theme.accent)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !app.isSystem {
                    Button(action: onUninstall) {
                        if compact { Image(systemName: "trash") } else { Label("Desinstalar", systemImage: "trash") }
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(disabled)
                    .help("Mover \(app.name) e seus resíduos para a Lixeira")
                }
            }
            if expanded, let leftovers = app.leftovers, !leftovers.isEmpty {
                VStack(spacing: 2) {
                    ForEach(leftovers) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                            Text(item.path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1).truncationMode(.middle).help(item.path)
                            Spacer(minLength: 4)
                            Text(formatBytes(item.sizeBytes)).font(.system(size: 11, weight: .semibold)).monospacedDigit().fixedSize()
                        }
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .contextMenu {
                            Button("Mostrar no Finder") { revealInFinder([item.path]) }
                            Button("Copiar caminho") { copyPath(item.path) }
                        }
                    }
                }
                .padding(.leading, 50)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(hovering || expanded ? 0.07 : 0.025)))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Mostrar no Finder") { revealInFinder([app.path]) }
            Button("Copiar caminho") { copyPath(app.path) }
        }
    }

    private func sizeColumn(_ title: String, _ bytes: Int, color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(formatBytes(bytes)).font(.system(size: 12, weight: .bold, design: .rounded)).monospacedDigit().foregroundStyle(color)
            Text(title).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.45))
        }
        .frame(width: 70, alignment: .trailing)
    }
}

// MARK: Selection bar

private struct DeepSelectionBar: View {
    @ObservedObject var state: DeepEnvState
    var envName: String
    var isLocal: Bool
    var isMac: Bool

    var body: some View {
        let count = state.selection.count
        let total = state.selectedBytes
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Neon.cyan)
            Text("\(count) selecionado(s) · \(formatBytes(total))")
                .font(.system(size: 12.5, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            ViewThatFits(in: .horizontal) {
                buttons(labels: true)
                buttons(labels: false)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Neon.cyan.opacity(0.3)))
    }

    private func buttons(labels: Bool) -> some View {
        HStack(spacing: 8) {
            Button { state.selection = [:] } label: {
                if labels { Text("Limpar seleção") } else { Image(systemName: "xmark") }
            }
            .buttonStyle(GlassButtonStyle()).help("Limpar seleção")
            if isLocal {
                Button { revealInFinder(state.selection.keys.sorted()) } label: {
                    if labels { Label("Mostrar no Finder", systemImage: "folder") } else { Image(systemName: "folder") }
                }
                .buttonStyle(GlassButtonStyle()).help("Mostrar no Finder")
            }
            Button { confirmTrash() } label: {
                Label(labels ? "Mover para Lixeira" : "Lixeira", systemImage: "trash.fill").lineLimit(1)
            }
            .buttonStyle(NeonButtonStyle())
            .disabled(state.busy)
        }
        .fixedSize()
    }

    private func confirmTrash() {
        let count = state.selection.count
        let place = isMac ? "Os itens vão para a Lixeira e podem ser restaurados."
                          : "Os itens vão para a Lixeira de \(envName) (~/.local/share/Trash) e podem ser restaurados."
        if confirmAlert("Mover \(count) item(ns) para a Lixeira?",
                        "Total: \(formatBytes(state.selectedBytes)) em \(envName). \(place)", button: "Mover para Lixeira") {
            Task { await state.trashSelected() }
        }
    }
}
