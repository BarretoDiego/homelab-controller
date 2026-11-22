import AppKit
import SwiftUI

// Explores and edits the memory of one host process: its mapped regions, a hex view of any address,
// the bytes read as numbers and text, a value search that can be narrowed as the value changes,
// and writes, each confirmed first. Everything goes through the host's `mem-tool`, as root.

@MainActor
final class MemoryExplorer: ObservableObject {
    enum Scope: String, CaseIterable, Identifiable {
        case heap, writable, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .heap: return "Heap e anônimas"
            case .writable: return "Graváveis"
            case .all: return "Todas"
            }
        }
    }

    static let pageSize = 256

    @Published var pid: Int?
    @Published var name = ""
    @Published var command = ""
    @Published var regions: [MemRegion] = []
    @Published var regionScope: Scope = .writable
    @Published var regionFilter = ""
    @Published var address: UInt64 = 0
    @Published var addressText = ""
    @Published var page: [UInt8] = []
    /// Offsets of the page that changed since the last read or were just written.
    @Published var changed: Set<Int> = []
    @Published var selected: Int = 0
    @Published var loading = false
    @Published var error: String?
    @Published var writeType: MemValueType = .int32
    @Published var writeText = ""
    @Published var searchType: MemValueType = .int32
    @Published var searchText = ""
    @Published var searchScope: Scope = .heap
    @Published var matches: [String] = []
    @Published var searchInfo: String?
    @Published var searching = false

    var visibleRegions: [MemRegion] {
        let needle = regionFilter.trimmingCharacters(in: .whitespaces).lowercased()
        return regions.filter { region in
            switch regionScope {
            case .heap: if !(region.anonymous && region.writable) { return false }
            case .writable: if !region.writable { return false }
            case .all: break
            }
            return needle.isEmpty || region.path.lowercased().contains(needle) || region.start.contains(needle)
        }
    }
    var selectedAddress: UInt64 { address &+ UInt64(selected) }
    var selectedBytes: [UInt8] { selected < page.count ? Array(page[selected...].prefix(24)) : [] }
    func region(of address: UInt64) -> MemRegion? { regions.first { $0.contains(address) } }

    private func call(_ model: Model, _ params: [String: Any], timeout: TimeInterval = 40) async -> MemToolReply? {
        var params = params
        params["pid"] = pid ?? 0
        var reply: MemToolReply? = await model.hostElevated("Explorar memória", command: "mem-tool", parameters: params,
                                                            timeout: timeout, ask: false) { $0.auth != false }
        if reply?.auth == false {
            reply = await model.hostElevated("Explorar memória", command: "mem-tool", parameters: params, timeout: timeout, ask: true) { $0.auth != false }
        }
        if reply == nil { error = "O host não respondeu." }
        else if reply?.ok == false { error = reply?.error.flatMap { $0.isEmpty ? nil : $0 } ?? "O host recusou." }
        else { error = nil }
        return reply
    }

    func open(pid: Int, name: String, _ model: Model) async {
        self.pid = pid
        self.name = name
        command = ""
        regions = []; page = []; matches = []; searchInfo = nil; changed = []; selected = 0; error = nil
        loading = true
        defer { loading = false }
        guard let reply = await call(model, ["op": "maps"]), reply.ok != false else { return }
        regions = reply.regions ?? []
        self.name = reply.name ?? name
        command = reply.command ?? ""
        if let start = regions.first(where: { $0.path == "[heap]" }) ?? regions.first(where: { $0.writable && $0.anonymous }) ?? regions.first {
            await go(start.startAddress, model)
        }
    }

    func close() {
        pid = nil
        regions = []; page = []; matches = []; searchInfo = nil; error = nil
    }

    func go(_ target: UInt64, _ model: Model, select: Int? = nil) async {
        let aligned = target & ~UInt64(15)
        loading = true
        defer { loading = false }
        guard let reply = await call(model, ["op": "read", "address": String(aligned, radix: 16), "length": MemoryExplorer.pageSize]),
              reply.ok != false, let bytes = reply.hex.flatMap(hexBytes) else { return }
        changed = aligned == address ? Set(zip(page, bytes).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)) : []
        address = aligned
        addressText = String(aligned, radix: 16)
        page = bytes
        selected = min(select ?? Int(target - aligned), max(bytes.count - 1, 0))
    }

    func goToTyped(_ model: Model) async {
        let text = addressText.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "0x", with: "")
        guard let target = UInt64(text, radix: 16) else { error = "Endereço inválido: use hexadecimal, como 7ffd1234a000."; return }
        await go(target, model)
    }

    func step(_ pages: Int, _ model: Model) async {
        let delta = UInt64(abs(pages) * MemoryExplorer.pageSize)
        await go(pages < 0 ? address &- delta : address &+ delta, model, select: selected)
    }

    func write(_ model: Model) async {
        guard let bytes = encodeMemValue(writeText, as: writeType), !bytes.isEmpty else {
            error = "Valor inválido para \(writeType.title)."
            return
        }
        let target = selectedAddress
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        guard confirmAlert("Gravar na memória de \(name) (PID " + String(pid ?? 0) + ")?",
                           "\(bytes.count) byte(s) em 0x\(String(target, radix: 16)): \(hex)\n\nO processo pode travar ou corromper dados. Não há como desfazer.",
                           button: "Gravar") else { return }
        guard let reply = await call(model, ["op": "write", "address": String(target, radix: 16), "hex": hex]) else { return }
        if reply.ok == true {
            model.notice = Model.Notice(text: "Gravado \(bytes.count) byte(s) em 0x\(String(target, radix: 16)) de \(name).", isError: false)
            let offset = selected
            await go(address, model, select: offset)
            changed = Set(offset..<min(offset + bytes.count, page.count))
        } else if reply.error == nil {
            error = "A gravação não conferiu: o kernel recusou parte dos bytes."
        }
    }

    func search(_ model: Model, refine: Bool) async {
        guard let bytes = encodeMemValue(searchText, as: searchType), !bytes.isEmpty else {
            error = "Valor inválido para \(searchType.title)."
            return
        }
        searching = true
        defer { searching = false }
        var params: [String: Any] = ["op": "search", "pattern": bytes.map { String(format: "%02x", $0) }.joined(), "max": 400]
        if refine { params["addresses"] = Array(matches.prefix(4000)) } else { params["scope"] = searchScope.rawValue }
        guard let reply = await call(model, params, timeout: 90), reply.ok != false else { return }
        let found = reply.matches ?? []
        let before = matches.count
        matches = found
        let scanned = Double(reply.scanned ?? 0) / 1_048_576
        searchInfo = refine ? "\(found.count) de \(before) ainda têm esse valor"
                            : "\(found.count)\(reply.truncated == true ? "+" : "") resultado(s) em \(String(format: "%.0f", scanned)) MB"
    }
}

struct MemoryExplorerView: View {
    @ObservedObject var model: Model
    @ObservedObject var explorer: MemoryExplorer
    var theme: Theme

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let regionsWidth = min(max(w * 0.22, 180), 270)
            let inspectorWidth = min(max(w * 0.22, 190), 260)
            VStack(alignment: .leading, spacing: 12) {
                header
                HStack(alignment: .top, spacing: 12) {
                    regionsPane.pane(10).frame(width: regionsWidth)
                    hexPane.pane(14).frame(maxWidth: .infinity)
                    inspectorPane(width: inspectorWidth).pane(12).frame(width: inspectorWidth)
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Button { explorer.close() } label: { Label("Memória", systemImage: "chevron.left") }
                .buttonStyle(GlassButtonStyle()).keyboardShortcut(.cancelAction)
            IconTile(icon: "magnifyingglass.circle.fill", theme: theme, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text("Explorar memória · \(explorer.name) (PID " + String(explorer.pid ?? 0) + ")")
                    .font(.system(size: 19, weight: .bold, design: .rounded)).lineLimit(1)
                Text(explorer.command.isEmpty ? "lendo os mapas do processo…" : explorer.command)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer()
            if let error = explorer.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Neon.amber).lineLimit(2).frame(maxWidth: 300, alignment: .trailing)
            } else {
                Label("Gravar pode travar o processo", systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
            }
            if explorer.loading { ProgressView().controlSize(.small) }
        }
    }

    // MARK: Regions

    private var regionsPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CardTitle(title: "Regiões", detail: "\(explorer.visibleRegions.count) de \(explorer.regions.count)")
                Spacer()
            }
            Picker("Regiões", selection: $explorer.regionScope) {
                ForEach(MemoryExplorer.Scope.allCases) { Text($0 == .heap ? "Heap" : $0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                TextField("Filtrar por arquivo ou endereço", text: $explorer.regionFilter).textFieldStyle(.plain).font(.system(size: 12))
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.25)))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(explorer.visibleRegions) { region in
                        let current = region.contains(explorer.address)
                        Button { Task { await explorer.go(region.startAddress, model) } } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(region.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text(region.perms).font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(region.writable ? theme.accent : .white.opacity(0.5))
                                }
                                HStack(spacing: 6) {
                                    Text(region.start).font(.system(size: 10, design: .monospaced)).foregroundStyle(.white.opacity(0.6))
                                    Spacer(minLength: 4)
                                    Text(formatBytes(Int(min(region.size, UInt64(Int.max))))
                                         + ((region.rssKB ?? 0) > 0 ? " · " + formatMemory(Double(region.rssKB ?? 0) / 1024) + " em RAM" : ""))
                                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(current ? 0.16 : 0.0001)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(region.path.isEmpty ? "memória anônima" : region.path)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    // MARK: Hex

    private var hexPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("0x").font(.system(size: 13, design: .monospaced)).foregroundStyle(.white.opacity(0.5))
                TextField("endereço", text: $explorer.addressText)
                    .textFieldStyle(.plain).font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .onSubmit { Task { await explorer.goToTyped(model) } }
                    .frame(minWidth: 90, maxWidth: 160)
                Button("Ir") { Task { await explorer.goToTyped(model) } }.buttonStyle(GlassButtonStyle())
                Spacer()
                Button { Task { await explorer.step(-1, model) } } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(GlassButtonStyle()).help("256 bytes antes")
                Button { Task { await explorer.step(1, model) } } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(GlassButtonStyle()).help("256 bytes depois")
                Button { Task { await explorer.go(explorer.address, model, select: explorer.selected) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(GlassButtonStyle()).help("Ler de novo; o que mudou fica destacado")
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.25)))
            if let region = explorer.region(of: explorer.address) {
                Text("\(region.title) · \(region.perms) · \(region.start)–\(region.end)")
                    .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
            }
            if explorer.page.isEmpty {
                VStack(spacing: 8) {
                    if explorer.loading { ProgressView() }
                    Text(explorer.loading ? "Lendo…" : "Escolha uma região ou digite um endereço.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    hexGrid
                }
            }
        }
    }

    private var hexGrid: some View {
        let rows = (explorer.page.count + 15) / 16
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                Text("").frame(width: 92, alignment: .leading)
                ForEach(0..<16, id: \.self) { column in
                    Text(String(format: "%X", column)).frame(width: 17)
                }
                Spacer().frame(width: 8)
                Text("ASCII")
            }
            .font(.system(size: 10, design: .monospaced)).foregroundStyle(.white.opacity(0.4))
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 0) {
                    Text(String(explorer.address &+ UInt64(row * 16), radix: 16))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.5))
                        .frame(width: 92, alignment: .leading)
                    ForEach(0..<16, id: \.self) { column in byteCell(row * 16 + column) }
                    Spacer().frame(width: 8)
                    Text(ascii(row)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
            }
        }
        .textSelection(.disabled)
    }

    @ViewBuilder private func byteCell(_ index: Int) -> some View {
        if index < explorer.page.count {
            let byte = explorer.page[index]
            let selected = index == explorer.selected
            Button { explorer.selected = index } label: {
                Text(String(format: "%02x", byte))
                    .font(.system(size: 10.5, weight: selected ? .bold : .regular, design: .monospaced))
                    .foregroundStyle(selected ? Color.black : (explorer.changed.contains(index) ? Neon.amber : (byte == 0 ? .white.opacity(0.3) : .white.opacity(0.92))))
                    .frame(width: 17, height: 17)
                    .background(RoundedRectangle(cornerRadius: 3).fill(selected ? theme.accent : (explorer.changed.contains(index) ? Neon.amber.opacity(0.18) : .clear)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: "Byte %02x no deslocamento %d", byte, index))
        } else {
            Text("  ").frame(width: 17)
        }
    }

    private func ascii(_ row: Int) -> String {
        let slice = explorer.page[min(row * 16, explorer.page.count)..<min(row * 16 + 16, explorer.page.count)]
        return String(slice.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "·" })
    }

    // MARK: Inspector, write and search

    private func inspectorPane(width: CGFloat) -> some View {
        let labelWidth = min(86, max(64, width * 0.36))
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    CardTitle(title: "Em 0x" + String(explorer.selectedAddress, radix: 16))
                    Spacer()
                    Button { copyToPasteboard("0x" + String(explorer.selectedAddress, radix: 16)) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6)).help("Copiar o endereço")
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(describeMemBytes(explorer.selectedBytes).enumerated()), id: \.offset) { _, row in
                        CopyableRow(row: row, labelWidth: labelWidth) { value, _ in copyToPasteboard(value) }
                    }
                }
                Divider().overlay(Color.white.opacity(0.15))
                CardTitle(title: "Gravar aqui")
                HStack(spacing: 6) {
                    Picker("Tipo", selection: $explorer.writeType) {
                        ForEach(MemValueType.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 92)
                    TextField("valor", text: $explorer.writeText).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                }
                Button { Task { await explorer.write(model) } } label: { Label("Gravar…", systemImage: "square.and.pencil") }
                    .buttonStyle(GlassButtonStyle()).disabled(explorer.writeText.isEmpty || explorer.page.isEmpty || model.busyAction != nil)
                Divider().overlay(Color.white.opacity(0.15))
                CardTitle(title: "Procurar valor")
                HStack(spacing: 6) {
                    Picker("Tipo", selection: $explorer.searchType) {
                        ForEach(MemValueType.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 92)
                    TextField("valor", text: $explorer.searchText).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                        .onSubmit { Task { await explorer.search(model, refine: false) } }
                }
                Picker("Onde", selection: $explorer.searchScope) {
                    ForEach(MemoryExplorer.Scope.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                HStack(spacing: 6) {
                    Button { Task { await explorer.search(model, refine: false) } } label: { Label("Buscar", systemImage: "magnifyingglass") }
                        .buttonStyle(GlassButtonStyle())
                    Button { Task { await explorer.search(model, refine: true) } } label: { Label("Refinar", systemImage: "line.3.horizontal.decrease") }
                        .buttonStyle(GlassButtonStyle()).disabled(explorer.matches.isEmpty)
                        .help("Mantém só os endereços que agora têm o novo valor")
                    if explorer.searching { ProgressView().controlSize(.small) }
                }
                .disabled(explorer.searchText.isEmpty || explorer.searching)
                if let info = explorer.searchInfo {
                    Text(info).font(.system(size: 11)).foregroundStyle(theme.accent)
                }
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(explorer.matches.prefix(200), id: \.self) { match in
                        Button {
                            if let target = UInt64(match, radix: 16) { Task { await explorer.go(target, model) } }
                        } label: {
                            HStack {
                                Text("0x" + match).font(.system(size: 11, design: .monospaced))
                                Spacer()
                                Text(UInt64(match, radix: 16).flatMap { explorer.region(of: $0)?.title } ?? "")
                                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .scrollIndicators(.never)
    }
}
