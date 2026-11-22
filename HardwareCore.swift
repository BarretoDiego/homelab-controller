import Foundation

// Models and pure logic of the Memória and Hardware sections: what the host script's `memory`,
// `hardware` and `tool-install` commands answer, how memory is split up, and the text that gets copied.

// MARK: - Live memory

struct SwapDevice: Codable, Equatable, Identifiable {
    var name: String
    var type: String
    var sizeMB: Double
    var usedMB: Double
    var priority: Int
    var id: String { name }
}

struct MemoryProcess: Codable, Equatable, Identifiable {
    var pid: Int
    var user: String
    var rssMB: Double
    var percent: Double
    var name: String
    var command: String
    var swapMB: Double
    var id: Int { pid }
}

struct MemoryGroup: Codable, Equatable, Identifiable {
    var name: String
    /// "slice" for the top of the systemd tree, "service" for system units, "user" for user units.
    var kind: String
    var memMB: Double
    var id: String { kind + ":" + name }
}

struct ContainerMemory: Codable, Equatable, Identifiable {
    var name: String
    var memMB: Double
    var limitMB: Double?
    var id: String { name }
}

struct EdacInfo: Codable, Equatable {
    var ce: Int
    var ue: Int
    var controllers: Int
}

struct MemorySnapshot: Codable, Equatable {
    /// /proc/meminfo as it is: kB, except the HugePages_ counters.
    var meminfo: [String: Int]
    var time: Double
    var swaps: [SwapDevice]?
    var pressure: [String: Double]?
    var vmstat: [String: Int]?
    var tunables: [String: String]?
    var edac: EdacInfo?
    var processes: [MemoryProcess]?
    var groups: [MemoryGroup]?
    var containers: [ContainerMemory]?

    func mb(_ key: String) -> Double { Double(meminfo[key] ?? 0) / 1024 }
    var totalMB: Double { mb("MemTotal") }
    var availableMB: Double { mb("MemAvailable") }
    /// What `free` calls used: neither free nor reclaimable cache.
    var usedMB: Double { max(0, totalMB - availableMB) }
    var swapTotalMB: Double { mb("SwapTotal") }
    var swapUsedMB: Double { max(0, mb("SwapTotal") - mb("SwapFree")) }
}

/// One band of the memory ring: what holds that part of RAM.
struct MemorySlice: Equatable, Identifiable {
    enum Kind: String, CaseIterable { case apps, kernel, shared, cache, buffers, free }
    var kind: Kind
    var megabytes: Double
    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .apps: return "Aplicativos"
        case .kernel: return "Kernel"
        case .shared: return "Compartilhada"
        case .cache: return "Cache de arquivos"
        case .buffers: return "Buffers"
        case .free: return "Livre"
        }
    }
    var detail: String {
        switch kind {
        case .apps: return "memória anônima dos processos"
        case .kernel: return "slab fixo, pilhas e tabelas de páginas"
        case .shared: return "tmpfs, /dev/shm e memória de vídeo"
        case .cache: return "devolvida assim que alguém precisar"
        case .buffers: return "metadados de disco"
        case .free: return "sem uso nenhum"
        }
    }
}

/// Splits MemTotal into parts that add up exactly: the cache figures of /proc/meminfo overlap
/// (Shmem is counted inside Cached), so each part is taken out once.
func memoryBreakdown(_ info: [String: Int]) -> [MemorySlice] {
    func mb(_ key: String) -> Double { Double(info[key] ?? 0) / 1024 }
    let total = mb("MemTotal")
    guard total > 0 else { return [] }
    let free = min(mb("MemFree"), total)
    let buffers = mb("Buffers")
    let shared = mb("Shmem")
    let cached = mb("Cached") + mb("SReclaimable")
    let kernel = mb("SUnreclaim") + mb("KernelStack") + mb("PageTables")
    let cache = max(0, cached - shared)
    let apps = max(0, total - free - buffers - cached - kernel)
    var slices = [MemorySlice(kind: .apps, megabytes: apps), MemorySlice(kind: .kernel, megabytes: kernel),
                  MemorySlice(kind: .shared, megabytes: shared), MemorySlice(kind: .cache, megabytes: cache),
                  MemorySlice(kind: .buffers, megabytes: buffers), MemorySlice(kind: .free, megabytes: free)]
    // Rounding in the kernel's counters can push the sum a little past the total; free absorbs it.
    let excess = slices.map(\.megabytes).reduce(0, +) - total
    if excess > 0, let last = slices.indices.last { slices[last].megabytes = max(0, slices[last].megabytes - excess) }
    return slices
}

/// Per-second rates between two snapshots, from the kernel's ever-growing counters.
struct MemoryRates: Equatable {
    var majorFaults: Double
    var swapIn: Double
    var swapOut: Double
}

func memoryRates(from old: MemorySnapshot?, to new: MemorySnapshot) -> MemoryRates? {
    guard let old, let a = old.vmstat, let b = new.vmstat, new.time > old.time else { return nil }
    let seconds = new.time - old.time
    func rate(_ key: String) -> Double { max(0, Double((b[key] ?? 0) - (a[key] ?? 0)) / seconds) }
    return MemoryRates(majorFaults: rate("pgmajfault"), swapIn: rate("pswpin"), swapOut: rate("pswpout"))
}

/// A point of the memory chart, in gigabytes.
struct MemorySample: Equatable, Identifiable {
    var time: Date
    var apps: Double
    var kernel: Double
    var cache: Double
    var swap: Double
    var id: Date { time }
}

// MARK: - Hardware report

struct HardwareRow: Codable, Equatable {
    var label: String
    var value: String

    init(_ label: String, _ value: String) { self.label = label; self.value = value }

    /// The host sends each row as a two-item array.
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        label = try container.decode(String.self)
        value = (try? container.decode(String.self)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(label)
        try container.encode(value)
    }
}

struct HardwareGroup: Codable, Equatable {
    var title: String
    var subtitle: String?
    var icon: String?
    var rows: [HardwareRow]
    var badges: [String]?
    var collapsed: Bool?
}

struct HardwareCategory: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var icon: String
    var summary: String?
    var groups: [HardwareGroup]
}

struct MemoryModule: Codable, Equatable {
    var locator: String
    var bank: String
    var installed: Bool
    var sizeMB: Double
    var type: String
    var typeDetail: String?
    var formFactor: String?
    var speed: String?
    var configuredSpeed: String?
    var manufacturer: String?
    var serial: String?
    var partNumber: String?
    var rank: String?
    var dataWidth: String?
    var totalWidth: String?
    var voltage: String?
    var minVoltage: String?
    var maxVoltage: String?
    var technology: String?
    var assetTag: String?
    var moduleManufacturerID: String?
    /// The speed printed in the part number, when there is one.
    var ratedSpeed: Int?
    var brand: String?
    var series: String?
    var kit: MemoryKit?

    /// "Corsair Vengeance RGB Pro"
    var brandLine: String { [brand ?? "", series ?? ""].filter { !$0.isEmpty }.joined(separator: " ") }

    /// "P0 CHANNEL A" → "A"; anything else stays as it is.
    var channel: String {
        if let range = bank.range(of: "CHANNEL ", options: .caseInsensitive) { return String(bank[range.upperBound...]) }
        return bank
    }
    var title: String { [bank, locator].filter { !$0.isEmpty }.joined(separator: " · ") }
    var sizeText: String { sizeMB >= 1024 ? String(format: "%.0f GB", sizeMB / 1024) : String(format: "%.0f MB", sizeMB) }
    var configuredMTs: Int? { firstNumber(configuredSpeed) }
    var maxMTs: Int? { firstNumber(speed) }

    var rows: [HardwareRow] {
        guard installed else { return [HardwareRow("Estado", "vazio")] }
        let pairs: [(String, String?)] = [
            ("Slot", title), ("Marca", brand), ("Linha", series), ("Kit", kit?.text), ("Tamanho", sizeText), ("Tipo", type), ("Formato", formFactor), ("Detalhe", typeDetail),
            ("Velocidade configurada", configuredSpeed), ("Velocidade máxima informada", speed),
            ("Velocidade do part number", ratedSpeed.map { "\($0) MT/s" }), ("Part number", partNumber),
            ("Fabricante", manufacturer), ("ID do fabricante", moduleManufacturerID), ("Número de série", serial),
            ("Rank", rank), ("Largura de dados", dataWidth), ("Largura total", totalWidth),
            ("Tensão configurada", voltage), ("Tensão mínima", minVoltage), ("Tensão máxima", maxVoltage),
            ("Tecnologia", technology), ("Etiqueta", assetTag)]
        return pairs.compactMap { label, value in value.flatMap { $0.isEmpty ? nil : HardwareRow(label, $0) } }
    }
}

/// What a part number says about the kit the module came in.
struct MemoryKit: Codable, Equatable {
    var totalGB: Int?
    var ddr: Int?
    var modules: Int?
    var speed: Int?
    var cl: Int?

    var text: String {
        let count = max(modules ?? 1, 1)
        var parts = ["\(count)×\((totalGB ?? 0) / count) GB"]
        if let ddr, let speed { parts.append("DDR\(ddr)-\(speed)") } else if let speed { parts.append("\(speed) MT/s") }
        if let cl { parts.append("CL\(cl)") }
        return parts.joined(separator: " ")
    }
}

private func firstNumber(_ text: String?) -> Int? {
    guard let text, let match = text.range(of: #"\d+"#, options: .regularExpression) else { return nil }
    return Int(text[match])
}

struct MemoryArrayInfo: Codable, Equatable {
    var maxCapacity: String?
    var slots: Int?
    var ecc: String?
    var location: String?
}

struct SensorReading: Codable, Equatable {
    var chip: String
    var label: String
    /// temp (°C), fan (RPM), percent, watts.
    var kind: String
    var value: Double
    var critical: Double?

    var unit: String {
        switch kind {
        case "temp": return "°C"
        case "fan": return "RPM"
        case "percent": return "%"
        case "watts": return "W"
        default: return ""
        }
    }
    var valueText: String { kind == "fan" ? String(format: "%.0f", value) : String(format: kind == "watts" ? "%.1f" : "%.0f", value) }
    /// Where the reading sits between cool and critical, for gauges.
    var fraction: Double {
        switch kind {
        case "temp": return min(max(value / (critical ?? 100), 0), 1)
        case "percent": return min(max(value / 100, 0), 1)
        case "fan": return min(max(value / 3000, 0), 1)
        default: return min(max(value / 250, 0), 1)
        }
    }
}

struct HardwareTool: Codable, Equatable, Identifiable {
    var id: String
    var package: String
    var purpose: String
    var installed: Bool
    var version: String?
    var candidate: String?
    var upgradable: Bool?
}

struct HardwareSummary: Codable, Equatable {
    var vendor: String?
    var product: String?
    var board: String?
    var os: String?
    var kernel: String?
    var hostname: String?
    var cpu: String?
    var cores: Int?
    var threads: Int?
    var memoryGB: Double?
    var memoryType: String?
    var memorySticks: Int?
    var memorySlots: Int?
    var gpu: String?
    var storage: String?
    var disks: Int?
}

struct HardwareReport: Codable, Equatable {
    var sections: [HardwareCategory]
    var tools: [HardwareTool]?
    var dimms: [MemoryModule]?
    var memoryArray: MemoryArrayInfo?
    var sensors: [SensorReading]?
    var cpuFrequencies: [Double]?
    var cpuMaxMHz: Double?
    var summary: HardwareSummary?
    /// Firmware tables (dmidecode) came in.
    var root: Bool
    var upgrades: [UpgradeCard]?
    /// False when sudo wanted a password nobody gave.
    var auth: Bool?
    var errors: [String]?

    func category(_ id: String) -> HardwareCategory? { sections.first { $0.id == id } }
}

/// What the memory looks like when it is running below what the modules are sold for.
func memorySpeedAdvice(_ modules: [MemoryModule]) -> String? {
    let installed = modules.filter(\.installed)
    guard let running = installed.compactMap(\.configuredMTs).min(),
          let rated = installed.compactMap(\.ratedSpeed).max(), rated > running + 100 else { return nil }
    return "Rodando a \(running) MT/s; o part number indica \(rated) MT/s. Ativar o perfil XMP/DOCP/EXPO na BIOS deve liberar a velocidade nominal."
}

/// "dual channel" when modules sit on more than one channel.
func memoryChannelMode(_ modules: [MemoryModule]) -> String? {
    let channels = Set(modules.filter(\.installed).map(\.channel).filter { !$0.isEmpty })
    switch channels.count {
    case 0: return nil
    case 1: return "canal único"
    case 2: return "dual channel"
    case 3: return "triple channel"
    case 4: return "quad channel"
    default: return "\(channels.count) canais"
    }
}

// MARK: - Upgrades

struct UpgradeAdvice: Codable, Equatable {
    /// good (recommended), tip, warn.
    var level: String
    var text: String
}

struct ShoppingItem: Codable, Equatable {
    var title: String
    var query: String
}

struct UpgradeCard: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var icon: String
    var current: [HardwareRow]
    var facts: [HardwareRow]
    var advice: [UpgradeAdvice]
    var shopping: [ShoppingItem]
}

enum ShoppingSite: String, CaseIterable, Identifiable {
    case google, mercadoLivre, kabum
    var id: String { rawValue }
    var title: String {
        switch self {
        case .google: return "Google Shopping"
        case .mercadoLivre: return "Mercado Livre"
        case .kabum: return "KaBuM!"
        }
    }
    func url(_ query: String) -> URL? {
        let words = query.split(separator: " ").map(String.init)
        switch self {
        case .google:
            var parts = URLComponents(string: "https://www.google.com/search")
            parts?.queryItems = [URLQueryItem(name: "tbm", value: "shop"), URLQueryItem(name: "q", value: query)]
            return parts?.url
        case .mercadoLivre:
            let slug = words.joined(separator: "-").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            return URL(string: "https://lista.mercadolivre.com.br/" + slug)
        case .kabum:
            let slug = words.joined(separator: "-").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            return URL(string: "https://www.kabum.com.br/busca/" + slug)
        }
    }
}

func upgradeText(_ cards: [UpgradeCard], host: String) -> String {
    var lines = ["UPGRADES — \(host)"]
    for card in cards {
        lines.append("")
        lines.append("== \(card.title.uppercased()) ==")
        lines += card.current.map { "\($0.label): \($0.value)" }
        lines += card.facts.map { "\($0.label): \($0.value)" }
        lines += card.advice.map { ($0.level == "warn" ? "! " : ($0.level == "good" ? "+ " : "- ")) + $0.text }
        if !card.shopping.isEmpty { lines.append("Buscar: " + card.shopping.map(\.query).joined(separator: " | ")) }
    }
    return lines.joined(separator: "\n") + "\n"
}

// MARK: - Memory explorer

struct MemRegion: Codable, Equatable, Identifiable {
    var start: String
    var end: String
    var perms: String
    var offset: String
    var path: String
    var rssKB: Int?
    var swapKB: Int?
    var id: String { start }
    var startAddress: UInt64 { UInt64(start, radix: 16) ?? 0 }
    var endAddress: UInt64 { UInt64(end, radix: 16) ?? 0 }
    var size: UInt64 { endAddress &- startAddress }
    var writable: Bool { perms.dropFirst().first == "w" }
    var readable: Bool { perms.first == "r" }
    var anonymous: Bool { path.isEmpty || path == "[heap]" || path == "[stack]" || path.hasPrefix("[anon") }
    var title: String {
        if path.isEmpty { return "anônima" }
        return path.hasPrefix("/") ? (path as NSString).lastPathComponent : path
    }
    func contains(_ address: UInt64) -> Bool { address >= startAddress && address < endAddress }
}

/// Every answer of the host's `mem-tool`: maps, read, write and search fill different parts.
struct MemToolReply: Codable, Equatable {
    var ok: Bool?
    var auth: Bool?
    var error: String?
    var regions: [MemRegion]?
    var name: String?
    var command: String?
    var address: String?
    var hex: String?
    var matches: [String]?
    var scanned: Int?
    var truncated: Bool?
}

enum MemValueType: String, CaseIterable, Identifiable {
    case int32, int64, int16, int8, float, double, text, hex
    var id: String { rawValue }
    var title: String {
        switch self {
        case .int8: return "Int8"
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .float: return "Float"
        case .double: return "Double"
        case .text: return "Texto"
        case .hex: return "Bytes hex"
        }
    }
}

func hexBytes(_ text: String) -> [UInt8]? {
    let clean = text.filter { !$0.isWhitespace }.lowercased().replacingOccurrences(of: "0x", with: "")
    guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
    var bytes: [UInt8] = []
    var index = clean.startIndex
    while index < clean.endIndex {
        let next = clean.index(index, offsetBy: 2)
        guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
        bytes.append(byte)
        index = next
    }
    return bytes
}

/// The bytes a value occupies in memory, little-endian like x86 and ARM.
func encodeMemValue(_ text: String, as type: MemValueType) -> [UInt8]? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    func integer<T: FixedWidthInteger>(_: T.Type) -> [UInt8]? {
        let value: T?
        if let signed = Int64(trimmed), let fitted = T(exactly: signed) { value = fitted }
        else if let unsigned = UInt64(trimmed), let fitted = T(exactly: unsigned) { value = fitted }
        else if let signed = Int64(trimmed), T.isSigned == false, signed < 0, signed >= -Int64(1) << (T.bitWidth - 1) {
            value = T(truncatingIfNeeded: signed)
        } else { value = nil }
        guard let value else { return nil }
        return withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
    switch type {
    case .int8: return integer(Int8.self) ?? integer(UInt8.self)
    case .int16: return integer(Int16.self) ?? integer(UInt16.self)
    case .int32: return integer(Int32.self) ?? integer(UInt32.self)
    case .int64: return integer(Int64.self) ?? integer(UInt64.self)
    case .float:
        guard let value = Float(trimmed.replacingOccurrences(of: ",", with: ".")) else { return nil }
        return withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
    case .double:
        guard let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")) else { return nil }
        return withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) }
    case .text:
        return trimmed.isEmpty ? nil : Array(text.utf8)
    case .hex:
        return hexBytes(text)
    }
}

/// The same bytes read as each type, for the inspector.
func describeMemBytes(_ bytes: [UInt8]) -> [HardwareRow] {
    func load<T: FixedWidthInteger>(_: T.Type) -> T? {
        guard bytes.count >= MemoryLayout<T>.size else { return nil }
        return bytes.prefix(MemoryLayout<T>.size).enumerated().reduce(T(0)) { $0 | (T(truncatingIfNeeded: $1.element) << ($1.offset * 8)) }
    }
    var rows: [HardwareRow] = []
    if let v = load(UInt8.self) { rows.append(HardwareRow("Int8 / UInt8", "\(Int8(bitPattern: v)) / \(v)")) }
    if let v = load(UInt16.self) { rows.append(HardwareRow("Int16 / UInt16", "\(Int16(bitPattern: v)) / \(v)")) }
    if let v = load(UInt32.self) {
        rows.append(HardwareRow("Int32", "\(Int32(bitPattern: v))"))
        rows.append(HardwareRow("UInt32", "\(v)"))
        rows.append(HardwareRow("Float", "\(Float(bitPattern: v))"))
    }
    if let v = load(UInt64.self) {
        rows.append(HardwareRow("Int64", "\(Int64(bitPattern: v))"))
        rows.append(HardwareRow("Double", "\(Double(bitPattern: v))"))
        rows.append(HardwareRow("Ponteiro", String(format: "0x%llx", v)))
    }
    let text = String(decoding: bytes.prefix(24).prefix { $0 != 0 }, as: UTF8.self)
    rows.append(HardwareRow("Texto", text.isEmpty ? "—" : text))
    return rows
}

// MARK: - Copying

enum CopyFormat: String, CaseIterable, Identifiable {
    case text, markdown, json
    var id: String { rawValue }
    var title: String {
        switch self {
        case .text: return "Texto"
        case .markdown: return "Markdown"
        case .json: return "JSON"
        }
    }
}

func hardwareText(_ group: HardwareGroup, format: CopyFormat = .text) -> String {
    let heading = [group.title, group.subtitle ?? ""].filter { !$0.isEmpty }.joined(separator: " — ")
    var lines: [String] = []
    switch format {
    case .markdown:
        lines.append("### " + heading)
        if let badges = group.badges, !badges.isEmpty { lines.append("") ; lines.append(badges.map { "`\($0)`" }.joined(separator: " ")) }
        if !group.rows.isEmpty {
            lines.append("")
            lines.append("| Campo | Valor |")
            lines.append("| --- | --- |")
            lines += group.rows.map { "| \($0.label) | \($0.value.replacingOccurrences(of: "|", with: "\\|")) |" }
        }
    case .text, .json:
        lines.append("-- " + heading + " --")
        if let badges = group.badges, !badges.isEmpty { lines.append("Recursos: " + badges.joined(separator: ", ")) }
        lines += group.rows.map { "\($0.label): \($0.value)" }
    }
    return lines.joined(separator: "\n")
}

func hardwareText(_ category: HardwareCategory, format: CopyFormat = .text) -> String {
    let title = format == .markdown ? "## " + category.title : "== " + category.title.uppercased() + " =="
    return ([title] + category.groups.map { hardwareText($0, format: format) }).joined(separator: "\n\n")
}

func hardwareText(_ report: HardwareReport, host: String, format: CopyFormat, date: Date = Date()) -> String {
    if format == .json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(report)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
    let stamp = date.formatted(date: .abbreviated, time: .shortened)
    let header = format == .markdown ? "# Hardware — \(host)\n\n_Gerado pelo Home Lab em \(stamp)_"
                                     : "HARDWARE — \(host)\nGerado pelo Home Lab em \(stamp)"
    return ([header] + report.sections.map { hardwareText($0, format: format) }).joined(separator: "\n\n") + "\n"
}
