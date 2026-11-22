import Foundation

// Pure models and connection planning: no AppKit, no I/O. Exercised by `HomeLab selftest`.

let freerdpPath = "/opt/homebrew/bin/sdl-freerdp"

enum Target: String, CaseIterable, Identifiable, Codable {
    case session
    case login
    var id: String { rawValue }
    var title: String { self == .session ? "Sessão atual" : "Login remoto" }
}

/// One RDP door of an environment, with the certificate it must present.
struct Endpoint: Equatable {
    var host: String
    var port: Int
    var fingerprint: String
    var windowTitle: String
    var keychainService: String
    var keychainAccount: String
    var keychainLabel: String
}

enum HostPlatform: String, Codable, Equatable {
    case linux
    case macos
    case ps4
    case tv
}

/// A machine the app can monitor and connect to.
struct HostEnvironment: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Name or address the RDP client dials (tailnet name when there is one).
    var rdpHost: String
    /// `ssh` destinations tried in order: aliases from ~/.ssh/config or user@host.
    var sshTargets: [String]
    var sessionPort: Int
    var sessionFingerprint: String
    var loginPort: Int?
    var loginFingerprint: String?
    var smbURL: String?
    var lanHost: String?
    var tailscaleName: String?
    var platform: HostPlatform? = nil
    var isLocal: Bool? = nil
    var macAddress: String? = nil
    var tvBrand: String? = nil
    var tvDeviceId: String? = nil

    /// The first environment keeps this id: its Keychain items were created by the helper that came
    /// before this app, under service names that do not carry an environment id.
    static let legacyID = "default"
    static let localMacID = "this-mac"
    /// Stands in while no environment is configured; it reaches nothing.
    static let placeholder = HostEnvironment(id: "", name: "Home Lab", rdpHost: "", sshTargets: [],
                                             sessionPort: 3390, sessionFingerprint: "")

    var effectivePlatform: HostPlatform { platform ?? .linux }
    var isLocalMac: Bool { isLocal == true }
    var isMac: Bool { effectivePlatform == .macos }
    var isPs4: Bool { effectivePlatform == .ps4 }
    var isTv: Bool { effectivePlatform == .tv }
    var isSpecialDevice: Bool { isPs4 || isTv }
    var menuSymbol: String {
        if isPs4 { return "gamecontroller.fill" }
        if isTv { return "tv.fill" }
        if isMac { return "desktopcomputer" }
        return "server.rack"
    }
    var isRpi: Bool {
        let joined = (id + " " + name + " " + (tailscaleName ?? "")).lowercased()
        return joined.contains("rpi") || joined.contains("raspberry")
    }
    var lanDeviceID: String? {
        if let tvDeviceId, !tvDeviceId.isEmpty { return tvDeviceId }
        if isPs4 { return "ps4" }
        if isLocalMac || isMac { return "mac" }
        if isRpi { return "rpi" }
        if id == HostEnvironment.legacyID || id.lowercased().contains("homelab") || name.lowercased().contains("home lab") {
            return "homelab"
        }
        return nil
    }

    static func localMac(name: String = "Mac mini (Este Mac)") -> HostEnvironment {
        HostEnvironment(
            id: localMacID,
            name: name,
            rdpHost: "localhost",
            sshTargets: [],
            sessionPort: 5900,
            sessionFingerprint: "",
            platform: .macos,
            isLocal: true
        )
    }

    var targets: [Target] { loginPort != nil && loginFingerprint != nil ? [.session, .login] : [.session] }

    func endpoint(_ target: Target) -> Endpoint? {
        let port: Int, fingerprint: String
        switch target {
        case .session: (port, fingerprint) = (sessionPort, sessionFingerprint)
        case .login:
            guard let p = loginPort, let f = loginFingerprint else { return nil }
            (port, fingerprint) = (p, f)
        }
        let legacy = id == HostEnvironment.legacyID
        return Endpoint(
            host: rdpHost, port: port, fingerprint: fingerprint,
            windowTitle: "\(name) — \(target.title.lowercased())",
            keychainService: legacy ? "com.codex.homelab-rdp.v1.\(port)" : "com.codex.homelab-rdp.v2.\(id).\(target.rawValue)",
            keychainAccount: legacy ? "endpoint-\(port)" : "rdp",
            keychainLabel: legacy ? (target == .session ? "Home Lab — sessão atual3390" : "Home Lab — login remoto3389")
                                  : "\(name) — RDP \(target.title.lowercased())")
    }

    var linuxPasswordService: String { "com.codex.homelab-host.v1." + id }
}

/// Accepts what a person pastes: `AA:BB:…`, upper case, spaces. Returns 64 lowercase hex digits or nil.
func normalizeFingerprint(_ text: String) -> String? {
    let hex = text.lowercased().filter { $0.isHexDigit }
    let separatorsOnly = text.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == " " }
    return hex.count == 64 && separatorsOnly ? hex : nil
}

/// `user@host`, a bare host, or an alias from ~/.ssh/config. Rejects anything ssh could read as an option.
func validSSHTarget(_ text: String) -> Bool {
    guard !text.isEmpty, text.count < 256, !text.hasPrefix("-") else { return false }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_@:[]")
    return text.allSatisfy { allowed.contains($0) } && text.filter { $0 == "@" }.count <= 1
}

/// Environment ids go into Keychain service names and file names.
func slug(_ name: String, taken: Set<String>) -> String {
    let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    var base = String(folded.map { $0.isLetter || $0.isNumber ? $0 : "-" })
    while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
    base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    if base.isEmpty { base = "ambiente" }
    var candidate = base, n = 2
    while taken.contains(candidate) || candidate == HostEnvironment.legacyID {
        candidate = "\(base)-\(n)"
        n += 1
    }
    return candidate
}

/// How the current session is shown. Maps to GNOME's `screen-share-mode`.
enum ScreenMode: String, CaseIterable, Identifiable {
    case virtual   // extend: host creates a virtual monitor sized by the client; works headless
    case mirror    // mirror-primary: needs a physical monitor on the host
    var id: String { rawValue }
    var gsettingsValue: String { self == .virtual ? "extend" : "mirror-primary" }
}

struct PixelSize: Equatable, Hashable {
    var width: Int
    var height: Int
    var text: String { "\(width)x\(height)" }

    init(_ width: Int, _ height: Int) { self.width = width; self.height = height }

    /// Parses "1920x1080". Rejects anything a virtual monitor could not sensibly use.
    init?(_ text: String) {
        let parts = text.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
              (640...7680).contains(w), (480...4320).contains(h) else { return nil }
        self.init(w, h)
    }

    /// Virtual monitors want even dimensions.
    var even: PixelSize { PixelSize(width - width % 2, height - height % 2) }

    /// Largest size with this aspect ratio that fits inside `box`, never upscaled.
    func fitted(in box: PixelSize) -> PixelSize {
        let scale = min(1.0, min(Double(box.width) / Double(width), Double(box.height) / Double(height)))
        let w = min(box.width, Int((Double(width) * scale).rounded()))
        let h = min(box.height, Int((Double(height) * scale).rounded()))
        return PixelSize(w, h).even
    }
}

enum SizeChoice: Equatable, Hashable {
    case fit            // window filling the usable area of the chosen Mac display
    case fullscreen
    case fixed(PixelSize)

    var storage: String {
        switch self {
        case .fit: return "fit"
        case .fullscreen: return "full"
        case .fixed(let s): return s.text
        }
    }

    init(storage: String) {
        switch storage {
        case "full": self = .fullscreen
        case "fit": self = .fit
        default: self = PixelSize(storage).map(SizeChoice.fixed) ?? .fit
        }
    }
}

/// A Mac display in FreeRDP/SDL coordinates (origin top-left of the main display).
struct LocalDisplay: Equatable, Hashable, Identifiable {
    var id: Int             // SDL monitor id, as printed by `sdl-freerdp /list:monitor`
    var name: String
    var originX: Int
    var originY: Int
    var size: PixelSize
    /// Area left for a window after the menu bar, Dock and title bar.
    var usableOriginX: Int
    var usableOriginY: Int
    var usable: PixelSize
}

struct ConnectPlan {
    var endpoint: Endpoint
    var target: Target
    var mode: ScreenMode
    var size: SizeChoice
    /// Mac displays to open on. More than one means one virtual screen per display, fullscreen.
    var displays: [LocalDisplay]
    /// Current resolution of the host's primary physical monitor, when it has one.
    var hostMonitor: PixelSize?
    var clipboard: Bool
}

enum PlanError: Error, Equatable {
    case mirrorNeedsHostMonitor
    case noLocalDisplay
}

func freerdpArguments(_ plan: ConnectPlan) throws -> [String] {
    var args = ["/v:" + plan.endpoint.host + ":" + String(plan.endpoint.port),
                "/sec:nla", "/cert:deny,fingerprint:sha256:" + plan.endpoint.fingerprint,
                "/from-stdin", "+force-console-callbacks",
                "+gfx", "+disp",
                "/t:" + plan.endpoint.windowTitle, "/log-level:OFF",
                plan.clipboard ? "+clipboard" : "-clipboard", "-grab-keyboard", "-grab-mouse"]
    guard let display = plan.displays.first else { throw PlanError.noLocalDisplay }

    func centered(_ window: PixelSize) -> String {
        let x = display.usableOriginX + max(0, (display.usable.width - window.width) / 2)
        let y = display.usableOriginY + max(0, (display.usable.height - window.height) / 2)
        return "/window-position:\(x)x\(y)"
    }

    // The remote login always gets its own virtual screen; only the current session can mirror.
    if plan.target == .session && plan.mode == .mirror {
        guard let host = plan.hostMonitor else { throw PlanError.mirrorNeedsHostMonitor }
        // The host keeps its own resolution; the picture is scaled into the local window.
        // FreeRDP treats smart-sizing and dynamic-resolution as mutually exclusive.
        if plan.size == .fullscreen {
            args += ["/size:" + host.text, "+f", "/monitors:\(display.id)", "/smart-sizing"]
        } else {
            let window = host.fitted(in: display.usable)
            args += ["/size:" + window.text, "/smart-sizing", centered(window)]
        }
        return args
    }

    if plan.displays.count > 1 {
        // The host creates one virtual monitor per Mac display, laid out like the Mac's.
        args += ["/multimon", "/monitors:" + plan.displays.map { String($0.id) }.joined(separator: ","),
                 "+f", "+dynamic-resolution"]
        return args
    }
    switch plan.size {
    case .fullscreen:
        args += ["/size:" + display.size.even.text, "+f", "/monitors:\(display.id)"]
    case .fit:
        args += ["/size:" + display.usable.even.text, centered(display.usable.even)]
    case .fixed(let requested):
        args += ["/size:" + requested.even.text, centered(requested.even)]
    }
    // Resizing the local window resizes the virtual monitor on the host.
    args.append("+dynamic-resolution")
    return args
}

/// Parses `sdl-freerdp /list:monitor` lines such as `     * [1] [LC34G55T] 3440x1440	+0+0`.
func parseMonitorList(_ text: String) -> [(id: Int, name: String, size: PixelSize, x: Int, y: Int)] {
    let pattern = #"\[(\d+)\]\s+\[(.*?)\]\s+(\d+)x(\d+)\s+([+-]\d+)([+-]\d+)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    var result: [(id: Int, name: String, size: PixelSize, x: Int, y: Int)] = []
    for line in text.split(separator: "\n") {
        let s = String(line)
        guard let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { continue }
        func group(_ i: Int) -> String { String(s[Range(m.range(at: i), in: s)!]) }
        guard let id = Int(group(1)), let w = Int(group(3)), let h = Int(group(4)),
              let x = Int(group(5)), let y = Int(group(6)) else { continue }
        result.append((id, group(2), PixelSize(w, h), x, y))
    }
    return result
}

/// The host script travels over ssh's stdin with its parameters on the first line,
/// so secrets never reach argv, the environment or a file on either machine.
func hostScriptInput(script: String, parameters: [String: Any]) -> Data {
    let json = (try? JSONSerialization.data(withJSONObject: parameters)) ?? Data("{}".utf8)
    return Data(("HOMELAB_PARAMS = \"" + json.base64EncodedString() + "\"\n" + script).utf8)
}

// MARK: - Host status

struct HostMonitor: Codable, Equatable {
    var connector: String
    var name: String
    var width: Int
    var height: Int
    var virtual: Bool
    var primary: Bool
    var size: PixelSize { PixelSize(width, height) }
}

struct GPUInfo: Codable, Equatable {
    var name: String
    var util: Double
    var memUsedMB: Double
    var memTotalMB: Double
    var temp: Double?
    var power: Double?
    var fan: Double?
}

struct DiskInfo: Codable, Equatable, Identifiable {
    var mount: String
    var totalGB: Double
    var usedGB: Double
    var id: String { mount }
    var percent: Double { totalGB > 0 ? usedGB / totalGB * 100 : 0 }
}

/// The disk to show: the chosen mount if the host still has it, otherwise root, otherwise the first.
func pickDisk(_ disks: [DiskInfo], mount: String) -> DiskInfo? {
    disks.first { $0.mount == mount } ?? disks.first { $0.mount == "/" } ?? disks.first
}

func nextDisk(_ disks: [DiskInfo], after mount: String?, step: Int = 1) -> DiskInfo? {
    guard !disks.isEmpty else { return nil }
    let current = disks.firstIndex { $0.mount == mount } ?? 0
    return disks[((current + step) % disks.count + disks.count) % disks.count]
}

struct ServiceInfo: Codable, Equatable, Identifiable {
    var name: String
    var active: String
    var sub: String
    var id: String { name }
}

struct TopProcess: Codable, Equatable, Identifiable {
    var pid: Int
    var name: String
    var cpu: Double
    var memMB: Double
    var id: Int { pid }
}

struct KeyringInfo: Codable, Equatable, Identifiable {
    var path: String
    var label: String
    var locked: Bool
    var items: Int
    var id: String { path }
}

/// Everything here is optional: a host missing a tool just shows less.
struct HostMetrics: Codable, Equatable {
    var osName: String?
    var kernel: String?
    var cpuModel: String?
    var cpuCores: Int?
    var cpuPercent: Double?
    var cpuTemp: Double?
    var loads: [Double]?
    var memTotalMB: Double?
    var memUsedMB: Double?
    var swapTotalMB: Double?
    var swapUsedMB: Double?
    var disks: [DiskInfo]?
    var gpu: GPUInfo?
    var rxKbps: Double?
    var txKbps: Double?
    var lanIP: String?
    var tailscaleIP: String?
    var services: [ServiceInfo]?
    var failedSystem: Int?
    var failedUser: Int?
    var containers: Int?
    var top: [TopProcess]?
}

struct HostStatus: Codable, Equatable {
    var hostname: String
    var uptimeSeconds: Int
    var load: String
    var remoteDesktopActive: Bool
    var shareMode: String
    var monitors: [HostMonitor]
    var physicalConnected: [String]
    var rdpClients: Int
    var locked: Bool?
    /// RDP ports the host is listening on, so the app need not knock on them itself.
    var listening: [Int]?
    var metrics: HostMetrics?
    var keyrings: [KeyringInfo]?
    /// Admin dialogs are pre-approved for this user (polkit rule installed).
    var polkitOpen: Bool?
    var sudoNeedsPassword: Bool?
    var user: String?
    var home: String?
    var packageInstalled: Bool?

    var physicalMonitors: [HostMonitor] { monitors.filter { !$0.virtual } }
    /// What `mirror-primary` would show.
    var mirrorSource: HostMonitor? { physicalMonitors.first { $0.primary } ?? physicalMonitors.first }
    var lockedKeyrings: [KeyringInfo] { (keyrings ?? []).filter(\.locked) }
}

// MARK: - Files

struct FileEntry: Codable, Equatable {
    var name: String
    var dir: Bool
    var link: Bool
    var size: Int
    var mtime: Int
}

struct FileListing: Codable, Equatable {
    var path: String
    var parent: String
    var entries: [FileEntry]
    var truncated: Bool
    var error: String?
}

struct FileRow: Identifiable, Equatable {
    var path: String
    var entry: FileEntry
    var depth: Int
    var id: String { path }
}

func joinPath(_ folder: String, _ name: String) -> String { folder.hasSuffix("/") ? folder + name : folder + "/" + name }

/// Flattens the folders the user opened into the rows the tree shows, depth first.
func fileRows(root: String, listings: [String: FileListing], expanded: Set<String>) -> [FileRow] {
    var rows: [FileRow] = []
    func walk(_ folder: String, _ depth: Int) {
        guard depth < 24, let listing = listings[folder] else { return }
        for entry in listing.entries {
            let path = joinPath(folder, entry.name)
            rows.append(FileRow(path: path, entry: entry, depth: depth))
            if entry.dir && expanded.contains(path) { walk(path, depth + 1) }
        }
    }
    walk(root, 0)
    return rows
}

func formatBytes(_ bytes: Int) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(max(0, bytes)), unit = 0
    while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
    return unit == 0 ? "\(Int(value)) B" : String(format: value >= 100 ? "%.0f %@" : "%.1f %@", value, units[unit])
}

// MARK: - Host actions

struct KeyringUnlock: Codable, Equatable {
    struct Result: Codable, Equatable {
        var label: String
        var ok: Bool
    }
    var ok: Bool
    var results: [Result]
}

struct SudoResult: Codable, Equatable {
    var ok: Bool
    /// False when sudo wanted a password and the one given (if any) was refused.
    var auth: Bool
    var code: Int?
    var output: String?
    var polkitOpen: Bool?
}

struct AdminAction: Identifiable, Equatable {
    var id: String
    var title: String
    var argv: [String]
    var env: [String: String] = [:]
    var timeout: Int = 120
    /// Asks before running: the host goes away or the change is slow to undo.
    var confirm: String?

    static let presets: [AdminAction] = [
        AdminAction(id: "grd", title: "Reiniciar o serviço de login remoto (3389)",
                    argv: ["systemctl", "restart", "gnome-remote-desktop.service"]),
        AdminAction(id: "reset-failed", title: "Limpar unidades com falha do systemd",
                    argv: ["systemctl", "reset-failed"]),
        AdminAction(id: "apt-update", title: "Atualizar lista de pacotes", argv: ["apt-get", "update"], timeout: 300),
        AdminAction(id: "apt-upgrade", title: "Instalar atualizações de pacotes", argv: ["apt-get", "-y", "upgrade"],
                    env: ["DEBIAN_FRONTEND": "noninteractive"], timeout: 900,
                    confirm: "Instalar todas as atualizações pendentes? Pode levar vários minutos e reiniciar serviços."),
        AdminAction(id: "reboot", title: "Reiniciar o host", argv: ["systemctl", "reboot"],
                    confirm: "Reiniciar o host agora? Sessões e trabalhos em andamento serão interrompidos."),
        AdminAction(id: "poweroff", title: "Desligar o host", argv: ["systemctl", "poweroff"],
                    confirm: "Desligar o host agora? Ele só volta se alguém ligar fisicamente."),
    ]

    static let macPresets: [AdminAction] = [
        AdminAction(id: "flush-dns", title: "Limpar cache DNS",
                    argv: ["sh", "-c", "dscacheutil -flushcache && killall -HUP mDNSResponder"]),
        AdminAction(id: "purge-ram", title: "Purgar cache de RAM",
                    argv: ["purge"]),
        AdminAction(id: "restart-vnc", title: "Reiniciar Compartilhamento de Tela",
                    argv: ["launchctl", "kickstart", "-k", "system/com.apple.screensharing"]),
        AdminAction(id: "macos-updates", title: "Verificar atualizações macOS",
                    argv: ["softwareupdate", "-l"], timeout: 180),
        AdminAction(id: "reboot", title: "Reiniciar o Mac",
                    argv: ["shutdown", "-r", "now"],
                    confirm: "Reiniciar este Mac agora? Aplicativos abertos serão encerrados."),
        AdminAction(id: "poweroff", title: "Desligar o Mac",
                    argv: ["shutdown", "-h", "now"],
                    confirm: "Desligar este Mac agora? Ele só volta se ligado fisicamente."),
    ]
}

// MARK: - Services, containers, processes

struct UnitInfo: Codable, Equatable, Identifiable {
    var scope: String          // "user" or "system"
    var name: String
    var description: String
    var active: String
    var sub: String
    var enabled: String
    var custom: Bool
    var result: String?
    var restarts: Int?
    var activeSeconds: Int?
    var memoryMB: Double?
    var pid: Int?
    var timer: String?
    var timerActive: Bool?
    var nextRun: String?
    /// Path of the unit file on the host, when it has one.
    var file: String?
    var id: String { scope + ":" + name }
    var shortName: String {
        if name.hasSuffix(".service") { return String(name.dropLast(8)) }
        if name.hasSuffix(".plist") { return String(name.dropLast(6)) }
        return name
    }
    var isRunning: Bool { active == "active" || active == "activating" }
    /// `enable`/`disable` only make sense for units with an install section.
    var canToggleBoot: Bool { enabled == "enabled" || enabled == "disabled" }
}

enum UnitFilter: String, CaseIterable, Identifiable {
    case mine, user, system
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mine: return "Meus"
        case .user: return "Usuário"
        case .system: return "Sistema"
        }
    }
}

/// Health of a unit in one word, for the dot and the label next to it.
enum Tone { case good, bad, busy, idle }

func unitTone(_ unit: UnitInfo) -> Tone {
    switch unit.active {
    case "active": return .good
    case "failed": return .bad
    case "activating", "deactivating", "reloading": return .busy
    default: return .idle
    }
}

func unitStateText(_ unit: UnitInfo) -> String {
    switch unit.active {
    case "active": return unit.sub == "exited" ? "concluído" : "em execução"
    case "failed": return "falhou"
    case "activating": return "iniciando"
    case "deactivating": return "parando"
    default: return unit.timer != nil ? (unit.timerActive == true ? "aguardando o timer" : "timer parado") : "parado"
    }
}

func filterUnits(_ units: [UnitInfo], filter: UnitFilter, search: String) -> [UnitInfo] {
    let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
    return units.filter { unit in
        switch filter {
        case .mine: guard unit.scope == "user" && unit.custom else { return false }
        case .user: guard unit.scope == "user" else { return false }
        case .system: guard unit.scope == "system" else { return false }
        }
        return needle.isEmpty || unit.name.lowercased().contains(needle) || unit.description.lowercased().contains(needle)
    }
}

/// Unit names go to systemctl or launchctl on the host; the host checks them again.
func validUnitName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count < 200, !name.hasPrefix("-"),
          !name.hasPrefix("."), !name.hasSuffix("."), !name.contains("..") else { return false }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@_.:-")
    guard name.allSatisfy({ allowed.contains($0) }) else { return false }
    if name.hasSuffix(".service") || name.hasSuffix(".timer") || name.hasSuffix(".plist") { return true }
    let blockedSuffixes = [".socket", ".target", ".mount", ".automount", ".swap", ".path", ".slice", ".scope", ".device"]
    guard !blockedSuffixes.contains(where: { name.hasSuffix($0) }) else { return false }
    return name.contains(".")
}

struct ContainerInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var image: String
    var state: String
    var status: String
    var ports: String
    var project: String
    var isRunning: Bool { state == "running" || state == "restarting" || state == "paused" }
}

func containerTone(_ container: ContainerInfo) -> Tone {
    switch container.state {
    case "running": return .good
    case "restarting", "paused", "created": return .busy
    case "dead": return .bad
    default: return container.status.contains("Exited (0)") || !container.status.contains("Exited") ? .idle : .bad
    }
}

func filterContainers(_ containers: [ContainerInfo], search: String) -> [ContainerInfo] {
    let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
    guard !needle.isEmpty else { return containers }
    return containers.filter { ($0.name + " " + $0.image + " " + $0.project).lowercased().contains(needle) }
}

struct ProcessRow: Codable, Equatable, Identifiable {
    var pid: Int
    var name: String
    var cpu: Double
    var memMB: Double
    var seconds: Int
    var user: String
    var own: Bool
    var command: String
    var id: Int { pid }
}

struct UnitList: Codable { var units: [UnitInfo] }
struct ContainerList: Codable {
    var available: Bool
    var containers: [ContainerInfo]
    var error: String?
}
struct ProcessList: Codable {
    var processes: [ProcessRow]
    var cores: Int?
}
struct ActionResult: Codable, Equatable {
    var ok: Bool
    var auth: Bool
    var output: String?
    /// Login and tunnel commands answer with an address to open.
    var url: String?
}
struct LogResult: Codable, Equatable {
    var ok: Bool
    var text: String
    var cpu: String?
    var memory: String?
}

func formatMemory(_ megabytes: Double) -> String {
    megabytes >= 1024 ? String(format: "%.1f GB", megabytes / 1024) : String(format: "%.0f MB", megabytes)
}

// MARK: - Docker details

struct EnvVar: Codable, Equatable, Identifiable {
    var key: String
    var value: String
    var id: String { key }
}

struct ContainerDetail: Codable, Equatable {
    var ok: Bool
    var error: String?
    var image: String?
    var created: String?
    var command: String?
    var restart: String?
    var health: String?
    var env: [EnvVar]?
    var mounts: [String]?
    var networks: [String]?
    var ports: [String]?
    var project: String?
    var composeFiles: [String]?
    var workingDir: String?
}

struct ImageInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var size: String
    var created: String
    var inUse: Bool
}

struct ImageList: Codable {
    var available: Bool
    var images: [ImageInfo]
}

struct FileContent: Codable, Equatable {
    var ok: Bool
    var auth: Bool?
    var path: String
    var content: String?
    var writable: Bool?
    var backup: Bool?
    var error: String?
}

// MARK: - Ports, Tailscale, Cloudflare

struct PortInfo: Codable, Equatable, Identifiable {
    var proto: String
    var port: Int
    /// "public" (every interface), "tailnet" (only the Tailscale address) or "local" (loopback only).
    var exposure: String
    var addresses: [String]
    var process: String
    var pid: Int
    var unit: String
    var container: String
    var ufwAllowed: Bool?
    var id: String { "\(proto)-\(port)-\(exposure)" }
    /// Who answers on this port, most specific name first.
    var owner: String {
        if !container.isEmpty { return container }
        if !unit.isEmpty { return unit.hasSuffix(".service") ? String(unit.dropLast(8)) : unit }
        return process.isEmpty ? "desconhecido" : process
    }
}

struct FirewallInfo: Codable, Equatable {
    var state: String
    var allowed: [Int]
    var rules: [String]
}

struct PortList: Codable {
    var ports: [PortInfo]
    var firewall: FirewallInfo
}

enum PortScope: String, CaseIterable, Identifiable {
    case all, lan, tailnet, local
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Todas"
        case .lan: return "Rede"
        case .tailnet: return "Tailnet"
        case .local: return "Só local"
        }
    }
}

func filterPorts(_ ports: [PortInfo], scope: PortScope, search: String, udp: Bool) -> [PortInfo] {
    let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
    return ports.filter { port in
        guard udp || port.proto == "tcp" else { return false }
        switch scope {
        case .all: break
        case .lan: guard port.exposure == "public" else { return false }
        case .tailnet: guard port.exposure == "tailnet" else { return false }
        case .local: guard port.exposure == "local" else { return false }
        }
        return needle.isEmpty || String(port.port).contains(needle)
            || (port.owner + " " + port.process + " " + port.unit).lowercased().contains(needle)
    }
}

func exposureTitle(_ exposure: String) -> String {
    ["public": "rede", "tailnet": "tailnet", "local": "só local"][exposure] ?? exposure
}

/// Where a browser on this Mac reaches a host port. Loopback-only ports need an SSH tunnel first:
/// pass the local end of that tunnel, or get nil. Local Mac ports open directly on localhost.
func portURL(_ port: PortInfo, environment: HostEnvironment, tunnelPort: Int?) -> URL? {
    guard port.proto == "tcp" else { return nil }
    let scheme = [443, 8443, 9443].contains(port.port) ? "https" : "http"
    if environment.isLocalMac {
        return URL(string: "\(scheme)://localhost:\(port.port)")
    }
    switch port.exposure {
    case "local": return tunnelPort.flatMap { URL(string: "\(scheme)://localhost:\($0)") }
    case "tailnet": return URL(string: "\(scheme)://\(environment.rdpHost):\(port.port)")
    default: return URL(string: "\(scheme)://\(environment.lanHost ?? environment.rdpHost):\(port.port)")
    }
}

struct ServeEntry: Codable, Equatable, Identifiable {
    var port: Int
    var path: String
    var funnel: Bool
    var target: String
    var url: String
    var id: String { "\(port)\(path)" }
}

struct TailscalePeer: Codable, Equatable, Identifiable {
    var name: String
    var ip: String
    var os: String
    var online: Bool
    var id: String { name + ip }
}

struct TailscaleInfo: Codable, Equatable {
    var installed: Bool
    var version: String?
    var state: String?
    var name: String?
    var ips: [String]?
    var tailnet: String?
    var health: [String]?
    var authURL: String?
    var serve: [ServeEntry]
    var peers: [TailscalePeer]
    var running: Bool { state == "Running" }
}

struct CloudflareTunnel: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var created: String
    var connections: Int
}

struct QuickTunnel: Codable, Equatable, Identifiable {
    var port: Int
    var url: String
    var id: Int { port }
}

struct CloudflareInfo: Codable, Equatable {
    var installed: Bool
    var version: String?
    var service: String?
    var serviceInstalled: Bool?
    var loggedIn: Bool?
    var config: String?
    var tunnels: [CloudflareTunnel]
    var quick: [QuickTunnel]
    var error: String?
}

/// Tailscale Funnel only publishes on these ports.
let funnelPorts = [443, 8443, 10000]

/// A local target for `tailscale serve`: a bare port or an http(s) URL on loopback.
func validServeTarget(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if let port = Int(trimmed) { return (1...65535).contains(port) }
    guard let url = URL(string: trimmed), let scheme = url.scheme, ["http", "https"].contains(scheme),
          let host = url.host, ["127.0.0.1", "localhost"].contains(host) else { return false }
    return url.port.map { (1...65535).contains($0) } ?? true
}

func validHostname(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2, text.count <= 253, (parts.last?.count ?? 0) >= 2 else { return false }
    return parts.allSatisfy { part in
        !part.isEmpty && part.count <= 63 && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

// MARK: - LAN Devices & Wake-on-LAN (via Raspberry Pi bridge)

struct LanDevice: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var hostname: String
    var ip: String?
    var altIps: [String]
    var mac: String?
    var altMacs: [String]
    var vendor: String
    var role: String
    var online: Bool
    var pingMs: Double?
    var sshOpen: Bool
    var agentOpen: Bool
    var filevaultLocked: Bool
    var tailscaleIp: String?
    var tailscaleName: String?
    var tailscaleOnline: Bool
    var wolCapable: Bool
    var managedHost: String?
    var capabilities: [String]
    var known: Bool
    var lastSeen: String?

    init(
        id: String,
        name: String,
        hostname: String = "",
        ip: String? = nil,
        altIps: [String] = [],
        mac: String? = nil,
        altMacs: [String] = [],
        vendor: String = "",
        role: String = "unknown",
        online: Bool = false,
        pingMs: Double? = nil,
        sshOpen: Bool = false,
        agentOpen: Bool = false,
        filevaultLocked: Bool = false,
        tailscaleIp: String? = nil,
        tailscaleName: String? = nil,
        tailscaleOnline: Bool = false,
        wolCapable: Bool = false,
        managedHost: String? = nil,
        capabilities: [String] = [],
        known: Bool = false,
        lastSeen: String? = nil
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.ip = ip
        self.altIps = altIps
        self.mac = mac
        self.altMacs = altMacs
        self.vendor = vendor
        self.role = role
        self.online = online
        self.pingMs = pingMs
        self.sshOpen = sshOpen
        self.agentOpen = agentOpen
        self.filevaultLocked = filevaultLocked
        self.tailscaleIp = tailscaleIp
        self.tailscaleName = tailscaleName
        self.tailscaleOnline = tailscaleOnline
        self.wolCapable = wolCapable
        self.managedHost = managedHost
        self.capabilities = capabilities
        self.known = known
        self.lastSeen = lastSeen
    }

    enum CodingKeys: String, CodingKey {
        case id, name, hostname, ip, altIps, mac, altMacs, vendor, role, online, pingMs
        case sshOpen, agentOpen, filevaultLocked, tailscaleIp, tailscaleName, tailscaleOnline
        case wolCapable, managedHost, capabilities, known, lastSeen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decodeIfPresent(String.self, forKey: .id)
        let decodedMac = try c.decodeIfPresent(String.self, forKey: .mac)
        let decodedIP = try c.decodeIfPresent(String.self, forKey: .ip)
        let fallbackID = decodedID ?? decodedMac ?? decodedIP ?? UUID().uuidString
        id = fallbackID
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? fallbackID
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        ip = decodedIP
        altIps = try c.decodeIfPresent([String].self, forKey: .altIps) ?? []
        mac = decodedMac
        altMacs = try c.decodeIfPresent([String].self, forKey: .altMacs) ?? []
        vendor = try c.decodeIfPresent(String.self, forKey: .vendor) ?? ""
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "unknown"
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        pingMs = try c.decodeIfPresent(Double.self, forKey: .pingMs)
        sshOpen = try c.decodeIfPresent(Bool.self, forKey: .sshOpen) ?? false
        agentOpen = try c.decodeIfPresent(Bool.self, forKey: .agentOpen) ?? false
        filevaultLocked = try c.decodeIfPresent(Bool.self, forKey: .filevaultLocked) ?? false
        tailscaleIp = try c.decodeIfPresent(String.self, forKey: .tailscaleIp)
        tailscaleName = try c.decodeIfPresent(String.self, forKey: .tailscaleName)
        tailscaleOnline = try c.decodeIfPresent(Bool.self, forKey: .tailscaleOnline) ?? false
        wolCapable = try c.decodeIfPresent(Bool.self, forKey: .wolCapable) ?? false
        managedHost = try c.decodeIfPresent(String.self, forKey: .managedHost)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        known = try c.decodeIfPresent(Bool.self, forKey: .known) ?? false
        if let str = try? c.decodeIfPresent(String.self, forKey: .lastSeen) {
            lastSeen = str
        } else if let num = try? c.decodeIfPresent(Double.self, forKey: .lastSeen) {
            lastSeen = String(Int(num))
        } else {
            lastSeen = nil
        }
    }

    var isManaged: Bool {
        guard let host = managedHost else { return false }
        return !host.isEmpty
    }

    var hasMac: Bool {
        !(mac?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) || !altMacs.isEmpty
    }

    var canWake: Bool {
        wolCapable || capabilities.contains("wake") || hasMac
    }

    var canSuspend: Bool {
        capabilities.contains("suspend") || managedHost == "homelab" || managedHost == "mac"
    }

    var canReboot: Bool {
        capabilities.contains("reboot") || isManaged
    }

    var canPoweroff: Bool {
        capabilities.contains("poweroff") || isManaged
    }

    var canUnlockFileVault: Bool {
        capabilities.contains("unlock-filevault") || managedHost == "mac" || id == "mac" || filevaultLocked
    }

    var roleTitle: String {
        switch role.lowercased() {
        case "gateway", "router": return "Roteador"
        case "ap": return "Access Point"
        case "server": return "Servidor"
        case "workstation": return "Estação"
        case "bridge": return "Bridge RPi"
        case "mobile", "phone": return "Celular"
        case "tv": return "TV"
        case "iot": return "IoT"
        case "nas": return "NAS"
        case "unknown", "": return "Dispositivo"
        default: return role
        }
    }

    var roleIcon: String {
        switch role.lowercased() {
        case "gateway", "router": return "wifi.router.fill"
        case "ap": return "wifi"
        case "server": return "server.rack"
        case "workstation": return "desktopcomputer"
        case "bridge": return "cpu.fill"
        case "mobile", "phone": return "iphone"
        case "tv": return "tv.fill"
        case "iot": return "sensor.tag.radiowaves.forward.fill"
        case "nas": return "externaldrive.connected.to.line.below.fill"
        default: return "network"
        }
    }
}

struct LanDevicesResponse: Codable, Equatable {
    var ok: Bool
    var subnet: String?
    var broadcast: String?
    var interface: String?
    var scannedAt: String?
    var devices: [LanDevice]
    var error: String?

    init(ok: Bool = true, subnet: String? = nil, broadcast: String? = nil, interface: String? = nil,
         scannedAt: String? = nil, devices: [LanDevice] = [], error: String? = nil) {
        self.ok = ok; self.subnet = subnet; self.broadcast = broadcast; self.interface = interface
        self.scannedAt = scannedAt; self.devices = devices; self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case ok, subnet, broadcast, interface, scannedAt, devices, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        subnet = try c.decodeIfPresent(String.self, forKey: .subnet)
        broadcast = try c.decodeIfPresent(String.self, forKey: .broadcast)
        interface = try c.decodeIfPresent(String.self, forKey: .interface)
        if let str = try? c.decodeIfPresent(String.self, forKey: .scannedAt) {
            scannedAt = str
        } else if let num = try? c.decodeIfPresent(Double.self, forKey: .scannedAt) {
            scannedAt = String(Int(num))
        } else {
            scannedAt = nil
        }
        devices = try c.decodeIfPresent([LanDevice].self, forKey: .devices) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct LanWakeResponse: Codable, Equatable {
    var ok: Bool
    var deviceId: String?
    var macs: [String]
    var broadcast: String?
    var packetsSent: Int
    var onlineAfterWait: Bool?
    var waitedSec: Double?
    var output: String?
    var error: String?

    init(ok: Bool, deviceId: String? = nil, macs: [String] = [], broadcast: String? = nil,
         packetsSent: Int = 0, onlineAfterWait: Bool? = nil, waitedSec: Double? = nil,
         output: String? = nil, error: String? = nil) {
        self.ok = ok; self.deviceId = deviceId; self.macs = macs; self.broadcast = broadcast
        self.packetsSent = packetsSent; self.onlineAfterWait = onlineAfterWait
        self.waitedSec = waitedSec; self.output = output; self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case ok, deviceId, macs, broadcast, packetsSent, onlineAfterWait, waitedSec, output, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        macs = try c.decodeIfPresent([String].self, forKey: .macs) ?? []
        broadcast = try c.decodeIfPresent(String.self, forKey: .broadcast)
        packetsSent = try c.decodeIfPresent(Int.self, forKey: .packetsSent) ?? 0
        onlineAfterWait = try c.decodeIfPresent(Bool.self, forKey: .onlineAfterWait)
        waitedSec = try c.decodeIfPresent(Double.self, forKey: .waitedSec)
        output = try c.decodeIfPresent(String.self, forKey: .output)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct LanDeviceSaveResponse: Codable, Equatable {
    var ok: Bool
    var device: LanDevice?
    var devices: [LanDevice]
    var error: String?

    enum CodingKeys: String, CodingKey { case ok, device, devices, error }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        device = try c.decodeIfPresent(LanDevice.self, forKey: .device)
        devices = try c.decodeIfPresent([LanDevice].self, forKey: .devices) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct LanDeviceDeleteResponse: Codable, Equatable {
    var ok: Bool
    var deleted: Bool
    var deviceId: String?
    var devices: [LanDevice]
    var error: String?

    enum CodingKeys: String, CodingKey { case ok, deleted, deviceId, devices, error }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        devices = try c.decodeIfPresent([LanDevice].self, forKey: .devices) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct LanDeviceActionResponse: Codable, Equatable {
    var ok: Bool
    var action: String?
    var deviceId: String?
    var ip: String?
    var online: Bool?
    var pingMs: Double?
    var sshOpen: Bool?
    var agentOpen: Bool?
    var filevaultLocked: Bool?
    var ports: [String: Bool]?
    var openPorts: [Int]?
    var method: String?
    var target: String?
    var auth: Bool?
    var unlocked: Bool?
    var username: String?
    var packetsSent: Int?
    var onlineAfterWait: Bool?
    var waitedSec: Double?
    var output: String?
    var error: String?
    var agentError: String?

    enum CodingKeys: String, CodingKey {
        case ok, action, deviceId, ip, online, pingMs, sshOpen, agentOpen, filevaultLocked
        case ports, openPorts, method, target, auth, unlocked, username
        case packetsSent, onlineAfterWait, waitedSec, output, error, agentError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        action = try c.decodeIfPresent(String.self, forKey: .action)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        ip = try c.decodeIfPresent(String.self, forKey: .ip)
        online = try c.decodeIfPresent(Bool.self, forKey: .online)
        pingMs = try c.decodeIfPresent(Double.self, forKey: .pingMs)
        sshOpen = try c.decodeIfPresent(Bool.self, forKey: .sshOpen)
        agentOpen = try c.decodeIfPresent(Bool.self, forKey: .agentOpen)
        filevaultLocked = try c.decodeIfPresent(Bool.self, forKey: .filevaultLocked)
        ports = try c.decodeIfPresent([String: Bool].self, forKey: .ports)
        openPorts = try c.decodeIfPresent([Int].self, forKey: .openPorts)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        auth = try c.decodeIfPresent(Bool.self, forKey: .auth)
        unlocked = try c.decodeIfPresent(Bool.self, forKey: .unlocked)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        packetsSent = try c.decodeIfPresent(Int.self, forKey: .packetsSent)
        onlineAfterWait = try c.decodeIfPresent(Bool.self, forKey: .onlineAfterWait)
        waitedSec = try c.decodeIfPresent(Double.self, forKey: .waitedSec)
        output = try c.decodeIfPresent(String.self, forKey: .output)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        agentError = try c.decodeIfPresent(String.self, forKey: .agentError)
    }
}

enum LanDeviceFilter: String, CaseIterable, Identifiable {
    case all, online, offline, managed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Todos"
        case .online: return "Online"
        case .offline: return "Offline"
        case .managed: return "Gerenciados"
        }
    }
}

func filterLanDevices(_ devices: [LanDevice], filter: LanDeviceFilter, search: String) -> [LanDevice] {
    let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return devices.filter { dev in
        switch filter {
        case .all: break
        case .online: guard dev.online else { return false }
        case .offline: guard !dev.online else { return false }
        case .managed: guard dev.isManaged else { return false }
        }
        guard !needle.isEmpty else { return true }
        let fields: [String] = [
            dev.id, dev.name, dev.hostname, dev.ip ?? "", dev.mac ?? "",
            dev.vendor, dev.role, dev.roleTitle, dev.tailscaleIp ?? "",
            dev.tailscaleName ?? "", dev.managedHost ?? "",
        ] + dev.altIps + dev.altMacs
        return fields.contains { $0.lowercased().contains(needle) }
    }
}

// MARK: - Updates

/// Releases are published here by the repository's GitHub Actions workflow.
let updateRepository = "BarretoDiego/homelab-controller"

struct ReleaseAsset: Codable, Equatable {
    var name: String
    var browser_download_url: String
    /// "sha256:<hex>", filled in by GitHub for uploaded assets.
    var digest: String?
    var size: Int?
}

struct ReleaseInfo: Codable, Equatable {
    var tag_name: String
    var name: String?
    var body: String?
    var html_url: String?
    var draft: Bool?
    var prerelease: Bool?
    var assets: [ReleaseAsset]

    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }
    /// The zipped app the updater installs; the DMG is for people.
    var appArchive: ReleaseAsset? { assets.first { $0.name.hasSuffix(".app.zip") } }
}

/// "v5.10.2" → [5, 10, 2]. Anything after the numbers (-beta, +build) is ignored.
func versionNumbers(_ text: String) -> [Int] {
    let trimmed = text.hasPrefix("v") ? String(text.dropFirst()) : text
    let core = trimmed.prefix { $0.isNumber || $0 == "." }
    return core.split(separator: ".").compactMap { Int($0) }
}

func isNewer(_ candidate: String, than current: String) -> Bool {
    let a = versionNumbers(candidate), b = versionNumbers(current)
    guard !a.isEmpty else { return false }
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}

/// The release to offer, if it is a finished one, newer than what is running, and carries the app.
func updateOffer(_ release: ReleaseInfo?, running: String) -> ReleaseInfo? {
    guard let release, release.draft != true, release.prerelease != true, release.appArchive != nil,
          isNewer(release.version, than: running) else { return nil }
    return release
}

// MARK: - System controls

/// Slow-changing facts the overview shows next to its quick actions.
struct SystemInfo: Codable, Equatable {
    var rebootRequired: Bool
    var updates: Int?
    var securityUpdates: Int?
    var powerProfile: String?
    var powerProfiles: [String]?
    var cacheMB: Double?
    var failedUser: Int?
    var failedSystem: Int?
    var sessions: Int?

    var failedUnits: Int { (failedUser ?? 0) + (failedSystem ?? 0) }
    var updatesText: String {
        guard let updates else { return "desconhecido" }
        if updates == 0 { return "em dia" }
        let security = securityUpdates ?? 0
        return "\(updates) pendente\(updates == 1 ? "" : "s")" + (security > 0 ? " · \(security) de segurança" : "")
    }
}

func powerProfileTitle(_ profile: String) -> String {
    ["performance": "Desempenho", "balanced": "Equilibrado", "power-saver": "Economia"][profile] ?? profile
}

// MARK: - Setup

struct RDPStatus: Codable, Equatable {
    var enabled: Bool
    var port: Int?
    var fingerprint: String?
    var hasCredentials: Bool?
}

struct DetectInfo: Codable, Equatable {
    var user: String
    var hostname: String
    var home: String?
    var osName: String?
    var desktop: String?
    var graphicalSession: Bool?
    var hasGrd: Bool?
    var hasOpenssl: Bool?
    var hasApt: Bool?
    var hasGi: Bool?
    var lanIP: String?
    var tailscaleIP: String?
    var tailscaleName: String?
    var sudoNeedsPassword: Bool?
    var packageInstalled: Bool?
    var rdp: RDPStatus?
    var loginRdp: RDPStatus?
    var smbShares: [String]?

    /// What still blocks desktop sharing, in the order the wizard fixes it.
    var missing: [String] {
        var list: [String] = []
        if desktop?.isEmpty != false { list.append("GNOME não encontrado: o compartilhamento usa o GNOME Remote Desktop") }
        if hasGrd != true { list.append("pacote gnome-remote-desktop") }
        if hasOpenssl != true { list.append("openssl") }
        if hasGi != true { list.append("python3-gi") }
        return list
    }
    var supported: Bool { desktop?.isEmpty == false }
    var needsPackages: Bool { hasGrd != true || hasOpenssl != true || hasGi != true }
    var needsSetup: Bool { rdp?.enabled != true || rdp?.fingerprint == nil || rdp?.hasCredentials != true }
}

struct SetupResult: Codable, Equatable {
    struct Step: Codable, Equatable, Identifiable {
        var name: String
        var ok: Bool
        var detail: String
        var id: String { name }
    }
    var ok: Bool
    var steps: [Step]?
    var rdp: RDPStatus?
    var error: String?
}

/// Builds the environment the wizard saves from what the host reported.
func makeEnvironment(name: String, sshTarget: String, detect: DetectInfo, rdp: RDPStatus,
                     taken: Set<String>) -> HostEnvironment? {
    guard let fingerprint = rdp.fingerprint.flatMap(normalizeFingerprint), let port = rdp.port else { return nil }
    // Prefer the tailnet name: it works from anywhere. Otherwise whatever ssh reached.
    let sshHost = sshTarget.split(separator: "@").last.map(String.init) ?? sshTarget
    let rdpHost = detect.tailscaleName ?? detect.lanIP ?? sshHost
    let login = detect.loginRdp
    let share = detect.smbShares?.first
    return HostEnvironment(
        id: slug(name, taken: taken), name: name, rdpHost: rdpHost, sshTargets: [sshTarget],
        sessionPort: port, sessionFingerprint: fingerprint,
        loginPort: login?.fingerprint.flatMap(normalizeFingerprint) != nil ? login?.port : nil,
        loginFingerprint: login?.port != nil ? login?.fingerprint.flatMap(normalizeFingerprint) : nil,
        smbURL: share.flatMap { s in detect.lanIP.map { "smb://\($0)/\(s)" } },
        lanHost: detect.lanIP,
        tailscaleName: detect.tailscaleName?.split(separator: ".").first.map(String.init))
}

// MARK: - Maintenance & Packages

struct PackageItem: Codable, Equatable, Identifiable {
    var name: String
    var version: String
    var latest: String?
    var outdated: Bool
    var kind: String?
    var manager: String
    var description: String?
    var id: String { "\(manager):\(kind ?? ""):\(name)" }
}

struct PackageManagerInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var icon: String
    var version: String?
    var installedCount: Int
    var outdatedCount: Int
    var canInstall: Bool?
    var canCleanup: Bool?
    var items: [PackageItem]
}

struct PackageReport: Codable, Equatable {
    var managers: [PackageManagerInfo]
    var totalInstalled: Int { managers.reduce(0) { $0 + $1.installedCount } }
    var totalOutdated: Int { managers.reduce(0) { $0 + $1.outdatedCount } }
}

func filterPackages(_ items: [PackageItem], outdatedOnly: Bool, search: String) -> [PackageItem] {
    let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
    return items.filter { item in
        if outdatedOnly && !item.outdated { return false }
        guard !needle.isEmpty else { return true }
        return item.name.lowercased().contains(needle)
            || (item.description?.lowercased().contains(needle) ?? false)
            || (item.kind?.lowercased().contains(needle) ?? false)
            || item.version.lowercased().contains(needle)
    }
}

/// Package names sent to brew, mise, npm or apt. Rejects flags and shell metacharacters.
func validPackageName(_ name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, trimmed.count < 160, !trimmed.hasPrefix("-") else { return false }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+@/:=")
    return trimmed.allSatisfy { allowed.contains($0) } && !trimmed.contains("..")
}

struct CleanupCategory: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var subtitle: String
    var icon: String
    var sizeMB: Double
    var itemCount: Int?
    var safe: Bool
    var path: String?
    var detail: String?
}

struct MaintenanceTask: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var subtitle: String
    var icon: String
    var needsSudo: Bool?
}

struct HeavyFolder: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var sizeMB: Double
    var id: String { path }
}

struct CleanupScan: Codable, Equatable {
    var totalReclaimableMB: Double
    var scannedAt: Double?
    var categories: [CleanupCategory]
    var maintenance: [MaintenanceTask]
    var topFolders: [HeavyFolder]?
}

struct CleanupResult: Codable, Equatable {
    var ok: Bool
    var auth: Bool
    var freedMB: Double?
    var output: String?
}

// MARK: - AI Agents

struct AIAgentInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var kind: String
    var installed: Bool
    var version: String?
    var path: String?
    var manager: String?
    var running: Bool?
    var canRunPrompt: Bool?
    var canUpdate: Bool?
    var canInstall: Bool?
    var canLaunch: Bool?
    var installHint: String?
    var updateHint: String?
    var icon: String?
    var accent: String?
}

struct AIAgentReport: Codable, Equatable {
    var agents: [AIAgentInfo]
    var defaultCwd: String?
}

struct AIAgentActionResult: Codable, Equatable {
    var ok: Bool
    var output: String?
    var version: String?
    var durationMs: Int?
    var error: String?
}

struct AgentChatEntry: Identifiable, Equatable {
    var id: UUID = UUID()
    var agentID: String = ""
    var agentName: String
    var prompt: String
    var response: String
    var ok: Bool
    var durationMs: Int?
    var timestamp: Date = Date()
}

func filterAIAgents(_ agents: [AIAgentInfo], installedOnly: Bool, search: String = "") -> [AIAgentInfo] {
    let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
    return agents.filter { agent in
        if installedOnly && !agent.installed { return false }
        guard !needle.isEmpty else { return true }
        return agent.name.lowercased().contains(needle)
            || agent.id.lowercased().contains(needle)
            || agent.kind.lowercased().contains(needle)
            || (agent.manager?.lowercased().contains(needle) ?? false)
            || (agent.version?.lowercased().contains(needle) ?? false)
    }
}

func formatDurationMs(_ ms: Int) -> String {
    if ms < 1000 { return "\(max(0, ms)) ms" }
    let tenths = (ms + 50) / 100
    if tenths < 600 { return "\(tenths / 10).\(tenths % 10)s" }
    let seconds = ms / 1000
    let mins = seconds / 60
    let rem = seconds % 60
    return "\(mins)m \(rem)s"
}

// MARK: - Formatting

struct TailscaleLink: Equatable {
    var direct: Bool
    var via: String
    var milliseconds: Int
}

/// Parses `tailscale ping` output, e.g. `pong from host (100.x) via 192.0.2.10:41641 in 2ms`.
func parseTailscalePing(_ text: String) -> TailscaleLink? {
    guard let regex = try? NSRegularExpression(pattern: #"via (\S+) in (\d+)\s*ms"#),
          let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let via = Range(m.range(at: 1), in: text), let ms = Range(m.range(at: 2), in: text),
          let value = Int(text[ms]) else { return nil }
    let path = String(text[via])
    return TailscaleLink(direct: !path.uppercased().hasPrefix("DERP"), via: path, milliseconds: value)
}

func formatRate(_ kbps: Double) -> String {
    if kbps >= 1024 { return String(format: "%.1f MB/s", kbps / 1024) }
    return String(format: "%.0f KB/s", max(0, kbps))
}

func formatGB(_ megabytes: Double) -> String { String(format: "%.1f", megabytes / 1024) }

func formatUptime(_ seconds: Int) -> String {
    let days = seconds / 86400, hours = seconds % 86400 / 3600, minutes = seconds % 3600 / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)min" }
    return "\(minutes)min"
}

// MARK: - PS4 & Smart TV

struct Ps4Ports: Codable, Equatable {
    var ftp: Bool
    var binLoader: Bool
    var klog: Bool
    var remotePlay: Bool

    init(ftp: Bool = false, binLoader: Bool = false, klog: Bool = false, remotePlay: Bool = false) {
        self.ftp = ftp
        self.binLoader = binLoader
        self.klog = klog
        self.remotePlay = remotePlay
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ftp = try c.decodeIfPresent(Bool.self, forKey: .ftp) ?? false
        binLoader = try c.decodeIfPresent(Bool.self, forKey: .binLoader) ?? false
        klog = try c.decodeIfPresent(Bool.self, forKey: .klog) ?? false
        remotePlay = try c.decodeIfPresent(Bool.self, forKey: .remotePlay) ?? false
    }
}

struct Ps4StatusResponse: Codable, Equatable {
    var ok: Bool
    var ip: String?
    var mac: String?
    var online: Bool
    var state: String
    var pingMs: Double?
    var hostName: String?
    var hostId: String?
    var firmware: String?
    var runningApp: String?
    var ports: Ps4Ports
    var webdavUrl: String?
    var plugins: [String]
    var apps: [String]
    var appsCount: Int
    var configIni: String?
    var error: String?

    var stateTitle: String {
        switch state.lowercased() {
        case "awake": return "Acordado"
        case "standby": return "Repouso"
        default: return online ? "Acordado" : "Offline"
        }
    }

    var isStandby: Bool { state.lowercased() == "standby" }
    var isAwake: Bool { state.lowercased() == "awake" || (online && !isStandby) }

    init(ok: Bool = false, ip: String? = nil, mac: String? = nil, online: Bool = false,
         state: String = "offline", pingMs: Double? = nil, hostName: String? = nil,
         hostId: String? = nil, firmware: String? = nil, runningApp: String? = nil,
         ports: Ps4Ports = Ps4Ports(), webdavUrl: String? = nil, plugins: [String] = [],
         apps: [String] = [], appsCount: Int? = nil, configIni: String? = nil, error: String? = nil) {
        self.ok = ok
        self.ip = ip
        self.mac = mac
        self.online = online
        self.state = state
        self.pingMs = pingMs
        self.hostName = hostName
        self.hostId = hostId
        self.firmware = firmware
        self.runningApp = runningApp
        self.ports = ports
        self.webdavUrl = webdavUrl
        self.plugins = plugins
        self.apps = apps
        self.appsCount = appsCount ?? apps.count
        self.configIni = configIni
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        ip = try c.decodeIfPresent(String.self, forKey: .ip)
        mac = try c.decodeIfPresent(String.self, forKey: .mac)
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? (online ? "awake" : "offline")
        pingMs = try c.decodeIfPresent(Double.self, forKey: .pingMs)
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName)
        hostId = try c.decodeIfPresent(String.self, forKey: .hostId)
        firmware = try c.decodeIfPresent(String.self, forKey: .firmware)
        runningApp = try c.decodeIfPresent(String.self, forKey: .runningApp)
        ports = try c.decodeIfPresent(Ps4Ports.self, forKey: .ports) ?? Ps4Ports()
        webdavUrl = try c.decodeIfPresent(String.self, forKey: .webdavUrl)
        plugins = try c.decodeIfPresent([String].self, forKey: .plugins) ?? []
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        appsCount = try c.decodeIfPresent(Int.self, forKey: .appsCount) ?? apps.count
        configIni = try c.decodeIfPresent(String.self, forKey: .configIni)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct Ps4FsEntry: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var isDir: Bool
    var size: Int
    var modified: String?
    var id: String { path }

    init(name: String, path: String, isDir: Bool = false, size: Int = 0, modified: String? = nil) {
        self.name = name
        self.path = path
        self.isDir = isDir
        self.size = size
        self.modified = modified
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? name
        isDir = try c.decodeIfPresent(Bool.self, forKey: .isDir) ?? false
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        if let str = try? c.decodeIfPresent(String.self, forKey: .modified) {
            modified = str
        } else if let ts = try? c.decodeIfPresent(Int.self, forKey: .modified) {
            modified = String(ts)
        } else {
            modified = nil
        }
    }
}

struct Ps4FsResponse: Codable, Equatable {
    var ok: Bool
    var path: String
    var parent: String?
    var entries: [Ps4FsEntry]
    var content: String?
    var size: Int?
    var truncated: Bool
    var message: String?
    var error: String?

    init(ok: Bool = false, path: String = "/", parent: String? = nil, entries: [Ps4FsEntry] = [],
         content: String? = nil, size: Int? = nil, truncated: Bool = false,
         message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.path = path
        self.parent = parent
        self.entries = entries
        self.content = content
        self.size = size
        self.truncated = truncated
        self.message = message
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        entries = try c.decodeIfPresent([Ps4FsEntry].self, forKey: .entries) ?? []
        content = try c.decodeIfPresent(String.self, forKey: .content)
        size = try c.decodeIfPresent(Int.self, forKey: .size)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct Ps4ActionResponse: Codable, Equatable {
    var ok: Bool
    var action: String?
    var output: String?
    var message: String?
    var error: String?

    init(ok: Bool = false, action: String? = nil, output: String? = nil, message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.action = action
        self.output = output
        self.message = message
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        action = try c.decodeIfPresent(String.self, forKey: .action)
        output = try c.decodeIfPresent(String.self, forKey: .output)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct TvAppShortcut: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var icon: String?

    init(id: String, name: String, icon: String? = nil) {
        self.id = id
        self.name = name
        self.icon = icon
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
    }

    static let defaults: [TvAppShortcut] = [
        TvAppShortcut(id: "youtube", name: "YouTube", icon: "youtube"),
        TvAppShortcut(id: "netflix", name: "Netflix", icon: "netflix"),
        TvAppShortcut(id: "prime", name: "Prime Video", icon: "prime"),
        TvAppShortcut(id: "disney", name: "Disney+", icon: "disney"),
        TvAppShortcut(id: "spotify", name: "Spotify", icon: "spotify"),
        TvAppShortcut(id: "globoplay", name: "Globoplay", icon: "globoplay"),
        TvAppShortcut(id: "twitch", name: "Twitch", icon: "twitch"),
        TvAppShortcut(id: "browser", name: "Navegador", icon: "globe"),
    ]
}

struct TvInputShortcut: Codable, Equatable, Identifiable {
    var id: String
    var name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
    }

    static let defaults: [TvInputShortcut] = [
        TvInputShortcut(id: "HDMI_1", name: "HDMI 1"),
        TvInputShortcut(id: "HDMI_2", name: "HDMI 2"),
        TvInputShortcut(id: "HDMI_3", name: "HDMI 3"),
    ]
}

struct TvStatusResponse: Codable, Equatable {
    var ok: Bool
    var id: String?
    var ip: String?
    var mac: String?
    var brand: String?
    var name: String?
    var model: String?
    var os: String?
    var online: Bool
    var powerState: String?
    var paired: Bool
    var pingMs: Double?
    var volume: Int?
    var muted: Bool?
    var currentApp: String?
    var ports: [Int]
    var apps: [TvAppShortcut]
    var inputs: [TvInputShortcut]
    var resolution: String?
    var wifiMac: String?
    var tokenAuthSupport: Bool?
    var error: String?

    var normalizedPower: String {
        let p = (powerState ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !p.isEmpty { return p }
        return online ? "on" : "offline"
    }

    var powerTitle: String {
        switch normalizedPower {
        case "on", "active": return "Ligada"
        case "standby": return "Standby"
        default: return online ? "Online" : "Offline"
        }
    }

    var isStandby: Bool { normalizedPower == "standby" }

    init(ok: Bool = false, id: String? = nil, ip: String? = nil, mac: String? = nil, brand: String? = nil,
         name: String? = nil, model: String? = nil, os: String? = nil, online: Bool = false,
         powerState: String? = nil, paired: Bool = false, pingMs: Double? = nil, volume: Int? = nil,
         muted: Bool? = nil, currentApp: String? = nil, ports: [Int] = [], apps: [TvAppShortcut] = [],
         inputs: [TvInputShortcut] = [], resolution: String? = nil, wifiMac: String? = nil,
         tokenAuthSupport: Bool? = nil, error: String? = nil) {
        self.ok = ok
        self.id = id
        self.ip = ip
        self.mac = mac
        self.brand = brand
        self.name = name
        self.model = model
        self.os = os
        self.online = online
        self.powerState = powerState
        self.paired = paired
        self.pingMs = pingMs
        self.volume = volume
        self.muted = muted
        self.currentApp = currentApp
        self.ports = ports
        self.apps = apps
        self.inputs = inputs
        self.resolution = resolution
        self.wifiMac = wifiMac
        self.tokenAuthSupport = tokenAuthSupport
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        id = try c.decodeIfPresent(String.self, forKey: .id)
        ip = try c.decodeIfPresent(String.self, forKey: .ip)
        mac = try c.decodeIfPresent(String.self, forKey: .mac)
        brand = try c.decodeIfPresent(String.self, forKey: .brand)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        os = try c.decodeIfPresent(String.self, forKey: .os)
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        powerState = try c.decodeIfPresent(String.self, forKey: .powerState)
        paired = try c.decodeIfPresent(Bool.self, forKey: .paired) ?? false
        pingMs = try c.decodeIfPresent(Double.self, forKey: .pingMs)
        if let v = try? c.decodeIfPresent(Int.self, forKey: .volume) {
            volume = v
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .volume) {
            volume = Int(d.rounded())
        } else {
            volume = nil
        }
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
        currentApp = try c.decodeIfPresent(String.self, forKey: .currentApp)
        ports = try c.decodeIfPresent([Int].self, forKey: .ports) ?? []
        apps = try c.decodeIfPresent([TvAppShortcut].self, forKey: .apps) ?? []
        inputs = try c.decodeIfPresent([TvInputShortcut].self, forKey: .inputs) ?? []
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution)
        wifiMac = try c.decodeIfPresent(String.self, forKey: .wifiMac)
        tokenAuthSupport = try c.decodeIfPresent(Bool.self, forKey: .tokenAuthSupport)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct TvActionResponse: Codable, Equatable {
    var ok: Bool
    var paired: Bool?
    var needsPairing: Bool?
    var message: String?
    var error: String?

    init(ok: Bool = false, paired: Bool? = nil, needsPairing: Bool? = nil, message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.paired = paired
        self.needsPairing = needsPairing
        self.message = message
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        paired = try c.decodeIfPresent(Bool.self, forKey: .paired)
        needsPairing = try c.decodeIfPresent(Bool.self, forKey: .needsPairing)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}
