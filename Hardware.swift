import AppKit
import Charts
import Combine
import SwiftUI

// Memória and Hardware sections. Both read from one HardwareCenter: the live memory picture is
// polled while Memória is open; the hardware report (firmware tables, disks, buses, sensors) is
// read once and on request, because it is slow and barely changes.

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

@MainActor
final class HardwareCenter: ObservableObject {
    enum Consumers: String, CaseIterable, Identifiable {
        case processes, containers, groups
        var id: String { rawValue }
        var title: String {
            switch self {
            case .processes: return "Processos"
            case .containers: return "Containers"
            case .groups: return "Serviços"
            }
        }
    }

    @Published var report: HardwareReport?
    @Published var loadingHardware = false
    @Published var hardwareFailed = false
    @Published var hardwareLoadedAt: Date?
    @Published var memory: MemorySnapshot?
    @Published var memoryFailed = false
    @Published var rates: MemoryRates?
    @Published var history: [MemorySample] = []
    @Published var category = "system"
    @Published var selectedSlot: Int?
    @Published var consumers: Consumers = .processes
    @Published var expanded: Set<String> = []
    /// What was just copied, shown for a moment next to the section title.
    @Published var copied: String?
    private var memoryLoading = false
    private var copiedReset: Task<Void, Never>?

    static let tools = "tools"
    static let upgrades = "upgrades"
    /// Owned here so it outlives the section view being rebuilt when the dock switches sections.
    let explorer = MemoryExplorer()
    var modules: [MemoryModule] { report?.dimms ?? [] }
    var missingTools: [HardwareTool] { (report?.tools ?? []).filter { !$0.installed } }

    func loadHardware(_ model: Model, ask: Bool = false) async {
        guard !loadingHardware else { return }
        loadingHardware = true
        defer { loadingHardware = false }
        let envID = model.environmentID
        let result: HardwareReport? = await model.hostElevated("Ler o hardware", command: "hardware", timeout: 120, ask: ask) { $0.auth != false }
        guard envID == model.environmentID else { return }
        if let result {
            report = result
            hardwareLoadedAt = Date()
            hardwareFailed = false
            if selectedSlot == nil || !(result.dimms?.indices.contains(selectedSlot!) ?? false) {
                selectedSlot = result.dimms?.firstIndex(where: \.installed)
            }
        } else if report == nil {
            hardwareFailed = true
        }
    }

    func loadMemory(_ model: Model) async {
        guard !memoryLoading else { return }
        memoryLoading = true
        defer { memoryLoading = false }
        let envID = model.environmentID
        let snapshot: MemorySnapshot? = await model.host("memory", ["limit": 30], timeout: 15)
        guard envID == model.environmentID else { return }
        guard let snapshot else { memoryFailed = memory == nil; return }
        memoryFailed = false
        rates = memoryRates(from: memory, to: snapshot)
        memory = snapshot
        let slices = memoryBreakdown(snapshot.meminfo)
        func gb(_ kinds: MemorySlice.Kind...) -> Double {
            slices.filter { kinds.contains($0.kind) }.map(\.megabytes).reduce(0, +) / 1024
        }
        history.append(MemorySample(time: Date(), apps: gb(.apps), kernel: gb(.kernel, .shared),
                                    cache: gb(.cache, .buffers), swap: snapshot.swapUsedMB / 1024))
        if history.count > 90 { history.removeFirst(history.count - 90) }
    }

    func install(_ tools: [HardwareTool], _ model: Model) async {
        guard !tools.isEmpty else { return }
        let names = tools.map(\.package).joined(separator: ", ")
        let result: ActionResult? = await model.privileged("Instalar \(names)", command: "tool-install",
                                                           parameters: ["packages": tools.map(\.package)], timeout: 960) { $0.auth }
        if let result {
            let detail = result.output?.split(separator: "\n").last.map(String.init) ?? ""
            model.notice = result.ok ? Model.Notice(text: "Instalado no host: \(names).", isError: false)
                                     : Model.Notice(text: "A instalação de \(names) falhou" + (detail.isEmpty ? "." : ": " + detail), isError: true)
        }
        await loadHardware(model)
    }

    // MARK: Freeing memory

    enum Cleanup: String, CaseIterable, Identifiable {
        case pagecache = "drop-pagecache", slab = "drop-slab", all = "drop-all", compact, swap = "swap-reset", full = "full-clean"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .pagecache: return "Liberar cache de arquivos"
            case .slab: return "Liberar dentries e inodes"
            case .all: return "Liberar todo o cache"
            case .compact: return "Compactar a memória"
            case .swap: return "Esvaziar a swap"
            case .full: return "Limpeza completa"
            }
        }
        var detail: String {
            switch self {
            case .pagecache: return "Descarta o cache de páginas; os arquivos são lidos do disco de novo quando alguém pedir."
            case .slab: return "Descarta os caches de diretórios e inodes do kernel."
            case .all: return "Cache de arquivos, dentries e inodes. O disco fica mais lento por alguns minutos."
            case .compact: return "Junta as páginas livres em blocos contíguos, o que ajuda huge pages e alocações grandes."
            case .swap: return "Traz tudo da swap de volta para a RAM (swapoff/swapon). Só roda se houver RAM livre com folga."
            case .full: return "Esvazia a swap, libera todo o cache e compacta a memória, nessa ordem."
            }
        }
        var icon: String {
            switch self {
            case .pagecache, .slab, .all: return "wind"
            case .compact: return "square.grid.3x3.middle.filled"
            case .swap: return "arrow.uturn.up.circle"
            case .full: return "sparkles"
            }
        }
    }

    func cleanup(_ kind: Cleanup, _ model: Model) async {
        let result: ActionResult? = await model.privileged(kind.title, command: "memory-action", parameters: ["action": kind.rawValue],
                                                           timeout: 720) { $0.auth }
        if let result {
            let detail = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            model.notice = Model.Notice(text: kind.title + (result.ok ? ": " : " falhou: ") + detail, isError: !result.ok)
        }
        await loadMemory(model)
    }

    /// Stops what holds memory: a process, a container or a systemd unit.
    func killProcess(_ process: MemoryProcess, force: Bool, _ model: Model) async {
        let verb = force ? "Forçar o encerramento de" : "Encerrar"
        guard confirmAlert("\(verb) \(process.name) (PID \(process.pid))?",
                           "Libera \(formatMemory(process.rssMB)) de RAM. " + (force ? "SIGKILL não deixa o processo salvar nada." : "Envia SIGTERM; o processo pode terminar limpo."),
                           button: force ? "Forçar" : "Encerrar") else { return }
        let result: ActionResult? = await model.privileged("\(verb) \(process.name)", command: "process-kill",
                                                           parameters: ["pid": process.pid, "signal": force ? "KILL" : "TERM"], timeout: 30) { $0.auth }
        report(result, "\(verb) \(process.name)", model)
        try? await Task.sleep(nanoseconds: 700_000_000)
        await loadMemory(model)
    }

    func containerAction(_ container: ContainerMemory, _ action: String, _ model: Model) async {
        let label = action == "stop" ? "Parar" : "Reiniciar"
        guard confirmAlert("\(label) o container \(container.name)?", "Ele usa \(formatMemory(container.memMB)) agora.", button: label) else { return }
        model.busyAction = "\(label) \(container.name)"
        let result: ActionResult? = await model.host("container-action", ["name": container.name, "action": action], timeout: 110)
        model.busyAction = nil
        report(result, "\(label) \(container.name)", model)
        await loadMemory(model)
    }

    func unitAction(_ group: MemoryGroup, _ action: String, _ model: Model) async {
        let label = action == "stop" ? "Parar" : "Reiniciar"
        guard group.kind != "slice" else { return }
        guard confirmAlert("\(label) o serviço \(group.name)?", "Ele usa \(formatMemory(group.memMB)) agora.", button: label) else { return }
        let unitName = (model.env.isMac || group.name.contains(".")) ? group.name : group.name + ".service"
        let params: [String: Any] = ["scope": group.kind == "user" ? "user" : "system", "unit": unitName, "action": action]
        let result: ActionResult?
        if group.kind == "user" {
            model.busyAction = "\(label) \(group.name)"
            result = await model.host("service-action", params, timeout: 80)
            model.busyAction = nil
        } else {
            result = await model.privileged("\(label) \(group.name)", command: "service-action", parameters: params, timeout: 80) { $0.auth }
        }
        report(result, "\(label) \(group.name)", model)
        await loadMemory(model)
    }

    private func report(_ result: ActionResult?, _ label: String, _ model: Model) {
        guard let result else { model.notice = Model.Notice(text: "\(label): o host não respondeu.", isError: true); return }
        let detail = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        model.notice = Model.Notice(text: result.ok ? "\(label): feito." : "\(label) falhou" + (detail.isEmpty ? "." : ": " + detail), isError: !result.ok)
    }

    func copy(_ text: String, label: String) {
        copyToPasteboard(text)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { copied = label }
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { self?.copied = nil }
        }
    }

    func copyAll(_ format: CopyFormat, host: String) {
        guard let report else { return }
        copy(hardwareText(report, host: host, format: format), label: "tudo em " + format.title)
    }

    func reset() {
        report = nil; memory = nil; rates = nil; history = []; selectedSlot = nil
        hardwareLoadedAt = nil; hardwareFailed = false; memoryFailed = false
    }
}

// MARK: - Shared pieces

enum MemoryPalette {
    static func color(_ kind: MemorySlice.Kind) -> Color {
        switch kind {
        case .apps: return Color(red: 1.0, green: 0.79, blue: 0.29)
        case .kernel: return Color(red: 1.0, green: 0.48, blue: 0.42)
        case .shared: return Neon.violet
        case .cache: return Neon.cyan
        case .buffers: return Color(red: 0.5, green: 0.66, blue: 1.0)
        case .free: return Color.white.opacity(0.16)
        }
    }
}

struct CopiedBadge: View {
    var text: String?
    var body: some View {
        if let text {
            Label("Copiado: " + text, systemImage: "doc.on.doc.fill")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Neon.green).lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.black.opacity(0.3)))
                .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }
}

/// A small caption over a card, the way the overview labels its cards.
struct CardTitle: View {
    var title: String
    var detail = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            if !detail.isEmpty {
                Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(1).truncationMode(.tail)
            }
        }
    }
}

struct IconTile: View {
    var icon: String
    var theme: Theme
    var size: CGFloat = 30
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .fill(LinearGradient(colors: [theme.accent.opacity(0.9), theme.glow.opacity(0.8)], startPoint: .top, endPoint: .bottom))
            Image(systemName: icon).font(.system(size: size * 0.43, weight: .semibold)).foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One label/value line. A click copies the value; the copy mark shows on hover.
struct CopyableRow: View {
    var row: HardwareRow
    var labelWidth: CGFloat = 150
    var copy: (String, String) -> Void
    @State private var hovering = false

    var body: some View {
        Button { copy(row.value, row.label) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(row.label).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6))
                    .frame(width: labelWidth, alignment: .leading).lineLimit(2)
                Text(row.value).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.95))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "doc.on.doc").font(.system(size: 10)).foregroundStyle(.white.opacity(hovering ? 0.75 : 0))
            }
            .padding(.vertical, 3).padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Clique para copiar")
        .contextMenu {
            Button("Copiar valor") { copy(row.value, row.label) }
            Button("Copiar \"\(row.label): valor\"") { copy(row.label + ": " + row.value, row.label) }
        }
        .accessibilityLabel(row.label + ": " + row.value)
        .accessibilityHint("Copia o valor")
    }
}

// MARK: - Memória

struct MemorySection: View {
    @ObservedObject var model: Model
    @ObservedObject var center: HardwareCenter
    @ObservedObject var explorer: MemoryExplorer
    var theme: Theme
    private let ticker = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    private var snapshot: MemorySnapshot? { center.memory }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if explorer.pid != nil {
                MemoryExplorerView(model: model, explorer: explorer, theme: theme).transition(.opacity)
            } else {
                overview.transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: explorer.pid)
        .task {
            await center.loadMemory(model)
            if center.report == nil { await center.loadHardware(model) }
#if SNAPSHOT
            // Development renders: open the explorer on a process.
            if let pid = ProcessInfo.processInfo.environment["HOMELAB_SNAP_EXPLORE"].flatMap(Int.init) {
                await explorer.open(pid: pid, name: "processo", model)
            }
#endif
        }
        .onReceive(ticker) { _ in
            // The explorer reads on demand; the overview behind it does not need to keep polling.
            guard explorer.pid == nil else { return }
            Task { await center.loadMemory(model) }
        }
        .onChange(of: model.environmentID) { _, _ in
            explorer.close()
            center.reset()
            Task { await center.loadMemory(model); await center.loadHardware(model) }
        }
    }

    private var overview: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let wide = w >= 920
            let needsScroll = !wide || h < 500
            let header = HStack(alignment: .bottom, spacing: 10) {
                SectionHeader(kicker: model.env.name, title: "Memória")
                Spacer(minLength: 6)
                CopiedBadge(text: center.copied)
                if center.memoryFailed {
                    Label(model.env.isLocalMac ? "Sem resposta local" : "O host não respondeu", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Neon.amber)
                }
                if let snapshot, w >= 780 { pressureChip(snapshot) }
                if let busy = model.busyAction {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(busy + "…").font(.system(size: 11.5)).lineLimit(1) }
                        .foregroundStyle(.white.opacity(0.8)).frame(maxWidth: 200)
                }
                cleanupMenu
                Button { Task { await center.loadMemory(model) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(GlassButtonStyle()).help("Atualizar agora")
            }
            let compWidth = min(max(w * 0.34, 290), 380)
            let swapWidth = min(max(w * 0.25, 220), 290)
            let modulesWidth = min(max(w * 0.48, 380), 560)
            VStack(alignment: .leading, spacing: 12) {
                header
                if needsScroll {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 12) {
                            if wide {
                                HStack(spacing: 12) {
                                    composition.frame(width: compWidth)
                                    historyCard.frame(maxWidth: .infinity)
                                    swapCard.frame(width: swapWidth)
                                }
                                .frame(height: 200)
                                HStack(spacing: 12) {
                                    modulesCard.frame(width: modulesWidth)
                                    consumersCard.frame(maxWidth: .infinity)
                                }
                                .frame(minHeight: 240)
                            } else {
                                HStack(spacing: 12) {
                                    composition.frame(maxWidth: .infinity)
                                    swapCard.frame(width: min(max(w * 0.40, 230), 310))
                                }
                                .frame(height: 200)
                                historyCard.frame(height: 168)
                                modulesCard.frame(minHeight: 210)
                                consumersCard.frame(height: 260)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        composition.frame(width: compWidth)
                        historyCard.frame(maxWidth: .infinity)
                        swapCard.frame(width: swapWidth)
                    }
                    .frame(height: 200)
                    HStack(spacing: 12) {
                        modulesCard.frame(width: modulesWidth)
                        consumersCard.frame(maxWidth: .infinity)
                    }
                    .frame(maxHeight: .infinity)
                }
            }
        }
    }

    private var cleanupMenu: some View {
        let items: [HardwareCenter.Cleanup] = model.env.isMac ? [.all] : HardwareCenter.Cleanup.allCases
        return Menu {
            ForEach(items) { kind in
                if !model.env.isMac && kind == .full { Divider() }
                let title = model.env.isMac ? "Purgar cache de RAM (purge)" : kind.title
                let detail = model.env.isMac ? "Libera o cache inativo de arquivos no macOS usando o comando purge." : kind.detail
                Button {
                    if confirmAlert(title + "?", detail, button: kind == .full ? "Limpar tudo" : "Continuar") {
                        Task { await center.cleanup(kind, model) }
                    }
                } label: { Label(title, systemImage: kind.icon) }
            }
        } label: {
            Label(model.env.isMac ? "Purgar RAM" : "Limpar memória", systemImage: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.15)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.25)))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(model.busyAction != nil)
        .help(model.env.isMac ? "Purgar cache de memória do macOS" : "Liberar cache, compactar, esvaziar a swap")
    }

    private func pressureChip(_ snapshot: MemorySnapshot) -> some View {
        let some = snapshot.pressure?["some60"] ?? 0
        let state: (String, Color) = some >= 10 ? ("sob pressão", Neon.red) : (some >= 1 ? ("pressão leve", Neon.amber) : ("folgada", Neon.green))
        return HStack(spacing: 6) {
            Circle().fill(state.1).frame(width: 8, height: 8)
            Text("Memória " + state.0).font(.system(size: 12, weight: .semibold))
            Text(String(format: "PSI %.1f%%", some)).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).monospacedDigit()
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.28)))
        .help("Pressure Stall Information: fração do último minuto em que alguma tarefa esperou por memória")
    }

    // MARK: Composition

    private var composition: some View {
        let slices = snapshot.map { memoryBreakdown($0.meminfo) } ?? []
        let total = snapshot?.totalMB ?? 0
        return HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.08), lineWidth: 18)
                ForEach(Array(arcs(slices, total: total).enumerated()), id: \.offset) { _, arc in
                    Circle().trim(from: arc.start, to: arc.end)
                        .stroke(MemoryPalette.color(arc.kind), style: StrokeStyle(lineWidth: 18, lineCap: .butt))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 0) {
                    Text(snapshot.map { formatGB($0.usedMB) } ?? "—").font(.system(size: 27, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("GB em uso").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.65))
                    if let snapshot, total > 0 {
                        Text(String(format: "%.0f%% de %@ GB", snapshot.usedMB / total * 100, formatGB(total)))
                            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(theme.accent).monospacedDigit()
                    }
                }
            }
            .frame(width: 148, height: 148)
            .animation(.spring(response: 0.7, dampingFraction: 0.85), value: slices)
            VStack(alignment: .leading, spacing: 5) {
                CardTitle(title: "Composição")
                ForEach(slices) { slice in
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2).fill(MemoryPalette.color(slice.kind)).frame(width: 9, height: 9)
                        Text(slice.title).font(.system(size: 11.5)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(formatGB(slice.megabytes)).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                    }
                    .help(slice.title + ": " + slice.detail)
                }
                Divider().overlay(Color.white.opacity(0.15))
                HStack {
                    Text("Disponível").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(theme.accent)
                    Spacer()
                    Text((snapshot.map { formatGB($0.availableMB) } ?? "—") + " GB").font(.system(size: 11.5, weight: .bold)).monospacedDigit()
                        .foregroundStyle(theme.accent)
                }
                .help("Livre mais o cache que o kernel devolve na hora")
            }
        }
        .pane(14)
        .accessibilityElement(children: .combine)
    }

    private struct Arc { var kind: MemorySlice.Kind; var start: Double; var end: Double }

    private func arcs(_ slices: [MemorySlice], total: Double) -> [Arc] {
        guard total > 0 else { return [] }
        var start = 0.0
        return slices.filter { $0.kind != .free }.map { slice in
            let end = min(1, start + slice.megabytes / total)
            defer { start = end }
            return Arc(kind: slice.kind, start: start, end: max(start, end - 0.004))
        }
    }

    // MARK: History

    private struct ChartPoint: Identifiable {
        var time: Date
        var series: String
        var value: Double
        var id: String { series + "\(time.timeIntervalSince1970)" }
    }

    private var historyCard: some View {
        let points = center.history.flatMap { sample in
            [ChartPoint(time: sample.time, series: "Aplicativos", value: sample.apps),
             ChartPoint(time: sample.time, series: "Kernel", value: sample.kernel),
             ChartPoint(time: sample.time, series: "Cache", value: sample.cache)]
        }
        let total = (snapshot?.totalMB ?? 1024) / 1024
        let committed = snapshot.map { ($0.mb("Committed_AS"), $0.mb("CommitLimit")) }
        let dirty = snapshot.map { $0.mb("Dirty") + $0.mb("Writeback") } ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                CardTitle(title: "Ao longo do tempo", detail: center.history.count > 1 ? "últimos \(Int(Date().timeIntervalSince(center.history[0].time) / 60) + 1) min" : "")
                Spacer()
                if let peak = center.history.map({ $0.apps + $0.kernel }).max() {
                    Text("pico " + String(format: "%.1f GB", peak)).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).monospacedDigit()
                }
            }
            if center.history.count < 2 {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Coletando amostras…").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart(points) { point in
                    AreaMark(x: .value("Hora", point.time), y: .value("GB", point.value), stacking: .standard)
                        .foregroundStyle(by: .value("Parte", point.series))
                        .interpolationMethod(.monotone)
                }
                .chartForegroundStyleScale(["Aplicativos": MemoryPalette.color(.apps).opacity(0.85),
                                            "Kernel": MemoryPalette.color(.kernel).opacity(0.85),
                                            "Cache": MemoryPalette.color(.cache).opacity(0.55)])
                .chartLegend(.hidden)
                .chartXAxis(.hidden)
                .chartYScale(domain: 0...max(total, 1))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine().foregroundStyle(Color.white.opacity(0.1))
                        AxisValueLabel {
                            if let gb = value.as(Double.self) {
                                Text("\(Int(gb)) GB").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                            }
                        }
                    }
                }
                .accessibilityLabel("Gráfico do uso de memória nos últimos minutos")
            }
            HStack(spacing: 14) {
                stat("Comprometida", committed.map { formatGB($0.0) + " / " + formatGB($0.1) + " GB" } ?? "—",
                     help: "Committed_AS / CommitLimit: quanto os processos já pediram ao kernel")
                stat("Suja", formatMemory(dirty), help: "Páginas alteradas esperando ir para o disco")
                if let huge = snapshot?.meminfo["HugePages_Total"], huge > 0 {
                    stat("Huge pages", "\(snapshot?.meminfo["HugePages_Free"] ?? 0)/\(huge) livres", help: "Páginas grandes reservadas")
                }
            }
        }
        .pane(14)
    }

    private func stat(_ title: String, _ value: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(.white.opacity(0.55))
            Text(value).font(.system(size: 11.5, weight: .semibold)).monospacedDigit().lineLimit(1)
        }
        .help(help)
    }

    // MARK: Swap and pressure

    private var swapCard: some View {
        let total = snapshot?.swapTotalMB ?? 0, used = snapshot?.swapUsedMB ?? 0
        let pressure = snapshot?.pressure ?? [:]
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                CardTitle(title: "Swap")
                Spacer()
                Text(total > 0 ? "\(formatGB(used)) de \(formatGB(total)) GB" : "desligada")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            MeterBar(fraction: total > 0 ? used / total : 0, color: loadColor(total > 0 ? used / total * 100 : 0, calm: theme.accent))
            ForEach(snapshot?.swaps ?? []) { device in
                Text("\(device.name) · \(device.type == "partition" ? "partição" : (device.type == "file" ? "arquivo" : device.type)) · prioridade \(device.priority)")
                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).truncationMode(.middle)
            }
            CardTitle(title: "Pressão", detail: "10 s · 1 min · 5 min").padding(.top, 2)
            pressureRow("Alguma espera", [pressure["some10"], pressure["some60"], pressure["some300"]])
            pressureRow("Tudo parado", [pressure["full10"], pressure["full60"], pressure["full300"]])
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                stat("Falhas maiores", center.rates.map { String(format: "%.0f/s", $0.majorFaults) } ?? "—",
                     help: "Páginas que precisaram vir do disco")
                stat("Swap ↓ ↑", center.rates.map { String(format: "%.0f · %.0f /s", $0.swapIn, $0.swapOut) } ?? "—",
                     help: "Páginas lidas e gravadas na swap por segundo")
                stat("OOM", "\(snapshot?.vmstat?["oom_kill"] ?? 0)", help: "Processos mortos por falta de memória desde o boot")
            }
            Text("swappiness \(snapshot?.tunables?["swappiness"] ?? "—") · cache pressure \(snapshot?.tunables?["vfs_cache_pressure"] ?? "—")")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
        }
        .pane(14)
    }

    private func pressureRow(_ title: String, _ values: [Double?]) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11)).frame(width: 84, alignment: .leading).lineLimit(1)
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                let v = value ?? 0
                VStack(spacing: 2) {
                    Text(String(format: "%.1f", v)).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(v >= 10 ? Neon.red : (v >= 1 ? Neon.amber : .white.opacity(0.85)))
                    MeterBar(fraction: min(v / 25, 1), color: v >= 10 ? Neon.red : (v >= 1 ? Neon.amber : theme.accent))
                }
            }
        }
    }

    // MARK: Modules

    private var modulesCard: some View {
        let modules = center.modules
        let installed = modules.filter(\.installed)
        let type = installed.first?.type ?? ""
        let headline = [modules.isEmpty ? nil : "\(installed.count) de \(modules.count) slots", type.isEmpty ? nil : type,
                        memoryChannelMode(modules), center.report?.memoryArray?.maxCapacity.map { "máx. " + $0 }]
            .compactMap { $0 }.joined(separator: " · ")
        let selected = center.selectedSlot.flatMap { modules.indices.contains($0) ? $0 : nil }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CardTitle(title: "Pentes de memória", detail: headline)
                Spacer(minLength: 4)
                if let advice = memorySpeedAdvice(modules), let running = installed.compactMap(\.configuredMTs).min(),
                   let rated = installed.compactMap(\.ratedSpeed).max() {
                    Label("XMP desligado · " + String(running) + "/" + String(rated) + " MT/s", systemImage: "speedometer")
                        .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Neon.amber).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Neon.amber.opacity(0.15)))
                        .help(advice)
                }
                if !modules.isEmpty {
                    Button {
                        center.copy(modules.map { hardwareText(HardwareGroup(title: $0.title, subtitle: nil, icon: nil, rows: $0.rows)) }
                            .joined(separator: "\n\n"), label: "pentes")
                    } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.65)).help("Copiar os detalhes de todos os slots")
                }
            }
            if modules.isEmpty {
                ModulesUnavailable(model: model, center: center, theme: theme)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    MemoryBoardView(modules: modules, selected: $center.selectedSlot, theme: theme)
                    moduleDetail(selected.map { modules[$0] }, modules: modules)
                }
            }
        }
        .pane(14)
    }

    private func moduleDetail(_ module: MemoryModule?, modules: [MemoryModule]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let module, module.installed {
                VStack(alignment: .leading, spacing: 1) {
                    Text(module.brandLine.isEmpty ? module.sizeText + " " + module.type : module.brandLine)
                        .font(.system(size: 15, weight: .bold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.8)
                    Text([module.title, module.kit.map { "kit " + $0.text }].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(theme.accent).lineLimit(1).minimumScaleFactor(0.8)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8, alignment: .topLeading), GridItem(.flexible(), spacing: 8, alignment: .topLeading)],
                          alignment: .leading, spacing: 7) {
                    fact("Tamanho", module.sizeText + " " + module.type)
                    fact("Rodando a", module.configuredSpeed ?? "—")
                    fact("Nominal (part number)", module.ratedSpeed.map { "\($0) MT/s" } ?? "—")
                    fact("Rank", module.rank.map { $0 == "2" ? "dual rank" : ($0 == "1" ? "single rank" : $0) } ?? "—")
                    fact("Tensão", module.voltage ?? "—")
                    fact("Formato", module.formFactor ?? "—")
                    fact("Part number", module.partNumber ?? "—")
                    fact("Nº de série", module.serial.flatMap { $0.isEmpty ? nil : $0 } ?? "não informado")
                }
            } else if let module {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Slot livre").font(.system(size: 15, weight: .bold, design: .rounded))
                    Text(module.title).font(.system(size: 11)).foregroundStyle(theme.accent)
                    let model = modules.first(where: \.installed)
                    Text("Aceita \(model?.type ?? "o mesmo tipo") \(model?.formFactor ?? "")"
                         + (center.report?.memoryArray?.maxCapacity.map { ", até \($0) no total" } ?? "")
                         + ". Para não perder dual channel, ocupe os slots livres em par, um em cada canal.")
                        .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
                    if let part = model?.partNumber {
                        Button { center.copy(part, label: "part number") } label: { Label("Copiar part number do kit atual", systemImage: "doc.on.doc") }
                            .buttonStyle(GlassButtonStyle())
                    }
                }
            } else {
                Text("Escolha um slot.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        Button { center.copy(value, label: label.lowercased()) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                Text(value).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Clique para copiar")
    }

    // MARK: Consumers

    private var consumersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CardTitle(title: "Quem está usando")
                Spacer()
                Picker("Lista", selection: $center.consumers) {
                    ForEach(HardwareCenter.Consumers.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(minWidth: 180, maxWidth: 250)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let total = snapshot?.totalMB ?? 0
                    switch center.consumers {
                    case .processes:
                        let rows = snapshot?.processes ?? []
                        let top = rows.map(\.rssMB).max() ?? 1
                        ForEach(rows) { row in
                            ConsumerRow(name: row.name, detail: "PID \(row.pid) · \(row.user)" + (row.swapMB >= 1 ? " · swap " + formatMemory(row.swapMB) : ""),
                                        megabytes: row.rssMB, top: top, total: total, help: row.command, theme: theme,
                                        actions: [
                                            .init(title: "Explorar memória", icon: "magnifyingglass") {
                                                Task { await explorerOpen(row) }
                                            },
                                            .init(title: "Encerrar", icon: "stop.circle") { Task { await center.killProcess(row, force: false, model) } },
                                            .init(title: "Forçar encerramento", icon: "xmark.octagon", destructive: true) {
                                                Task { await center.killProcess(row, force: true, model) }
                                            }],
                                        copy: { center.copy(row.command, label: row.name) })
                        }
                    case .containers:
                        let rows = snapshot?.containers ?? []
                        let top = rows.map(\.memMB).max() ?? 1
                        if rows.isEmpty { empty("Nenhum container em execução, ou o Docker não respondeu.") }
                        ForEach(rows) { row in
                            ConsumerRow(name: row.name, detail: row.limitMB.map { "limite " + formatMemory($0) } ?? "sem limite",
                                        megabytes: row.memMB, top: top, total: total, help: row.name, theme: theme,
                                        actions: [
                                            .init(title: "Reiniciar", icon: "arrow.clockwise") { Task { await center.containerAction(row, "restart", model) } },
                                            .init(title: "Parar", icon: "stop.circle", destructive: true) { Task { await center.containerAction(row, "stop", model) } }],
                                        copy: { center.copy(row.name, label: row.name) })
                        }
                    case .groups:
                        let rows = (snapshot?.groups ?? []).sorted { $0.kind == $1.kind ? $0.memMB > $1.memMB : $0.kind == "slice" }
                        let top = rows.map(\.memMB).max() ?? 1
                        ForEach(rows) { row in
                            let detailText = model.env.isMac
                                ? (row.kind == "user" ? "LaunchAgent do usuário" : "LaunchDaemon do sistema")
                                : (row.kind == "slice" ? "grupo do systemd" : (row.kind == "user" ? "serviço do usuário" : "serviço do sistema"))
                            ConsumerRow(name: row.name, detail: detailText,
                                        megabytes: row.memMB, top: top, total: total, help: row.name, theme: theme,
                                        actions: row.kind == "slice" ? [] : [
                                            .init(title: "Reiniciar", icon: "arrow.clockwise") { Task { await center.unitAction(row, "restart", model) } },
                                            .init(title: "Parar", icon: "stop.circle", destructive: true) { Task { await center.unitAction(row, "stop", model) } }],
                                        copy: { center.copy(row.name, label: row.name) })
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .disabled(model.busyAction != nil)
        }
        .pane(14)
    }

    private func explorerOpen(_ row: MemoryProcess) async {
        await explorer.open(pid: row.pid, name: row.name, model)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).frame(maxWidth: .infinity).padding(.vertical, 24)
    }
}

/// A memory consumer with its share of RAM; its actions show on hover and in the context menu.
struct ConsumerRow: View {
    struct Action {
        var title: String
        var icon: String
        var destructive = false
        var run: () -> Void
    }

    var name: String
    var detail: String
    var megabytes: Double
    var top: Double
    var total: Double
    var help: String
    var theme: Theme
    var actions: [Action]
    var copy: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 3) {
            HStack(alignment: .center, spacing: 6) {
                Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if hovering {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                        Button(action: action.run) { Image(systemName: action.icon).font(.system(size: 12, weight: .semibold)) }
                            .buttonStyle(.plain)
                            .foregroundStyle(action.destructive ? Neon.red : .white.opacity(0.85))
                            .help(action.title)
                            .accessibilityLabel(action.title + " " + name)
                    }
                }
                Text(formatMemory(megabytes)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                if total > 0 {
                    Text(String(format: "%.1f%%", megabytes / total * 100)).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55))
                        .monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            }
            MeterBar(fraction: megabytes / max(top, 1), color: theme.accent.opacity(0.85))
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(hovering ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(help)
        .contextMenu {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                Button(action.title, action: action.run)
            }
            if !actions.isEmpty { Divider() }
            Button("Copiar", action: copy)
        }
        .accessibilityElement(children: .contain)
    }
}

/// The memory slots seen from above, standing on the board grouped by channel.
struct MemoryBoardView: View {
    var modules: [MemoryModule]
    @Binding var selected: Int?
    var theme: Theme
    var height: CGFloat = 132

    private var channels: [String] {
        var seen: [String] = []
        for module in modules where !seen.contains(module.channel) { seen.append(module.channel) }
        return seen
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 16) {
            ForEach(channels, id: \.self) { channel in
                VStack(spacing: 5) {
                    Text(channel.isEmpty ? "Slots" : "Canal " + channel).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.8))
                    HStack(spacing: 9) {
                        ForEach(modules.indices.filter { modules[$0].channel == channel }, id: \.self) { index in
                            stick(index)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.12, blue: 0.09).opacity(0.85), Color.black.opacity(0.35)],
                                 startPoint: .top, endPoint: .bottom)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
    }

    private func stick(_ index: Int) -> some View {
        let module = modules[index]
        let isSelected = selected == index
        return Button { selected = index } label: {
            VStack(spacing: 4) {
                ZStack {
                    // The slot: a dark rail with a latch at each end.
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.black.opacity(0.55)).frame(width: 30, height: height)
                    VStack {
                        latch
                        Spacer()
                        latch
                    }
                    .frame(height: height + 6)
                    if module.installed {
                        ZStack {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(LinearGradient(colors: [theme.accent, theme.glow], startPoint: .top, endPoint: .bottom))
                            VStack(spacing: 5) {
                                ForEach(0..<8, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 1).fill(Color.black.opacity(0.28)).frame(width: 8, height: 8)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 3)
                            Text(module.sizeText + " " + module.type)
                                .font(.system(size: 10.5, weight: .heavy, design: .rounded)).foregroundStyle(.black.opacity(0.75))
                                .fixedSize().rotationEffect(.degrees(-90)).offset(x: -3)
                        }
                        .frame(width: 24, height: height - 10)
                        .shadow(color: isSelected ? theme.glow : .clear, radius: 8)
                    } else {
                        Text("livre").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.4))
                            .fixedSize().rotationEffect(.degrees(-90))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.white.opacity(isSelected ? 0.95 : 0), lineWidth: 1.5).padding(-3))
                Text(module.locator.replacingOccurrences(of: "DIMM ", with: "D")).font(.system(size: 9.5, weight: isSelected ? .bold : .regular))
                    .foregroundStyle(.white.opacity(isSelected ? 0.95 : 0.55))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(module.title + (module.installed ? " · " + module.sizeText + " " + module.type : " · livre"))
        .accessibilityLabel(module.title + (module.installed ? ", " + module.sizeText + " " + module.type : ", livre"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var latch: some View {
        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.35)).frame(width: 34, height: 4)
    }
}

/// Why there is no slot map, and the button that fixes it.
struct ModulesUnavailable: View {
    @ObservedObject var model: Model
    @ObservedObject var center: HardwareCenter
    var theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if center.loadingHardware {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Lendo informações de hardware…").font(.system(size: 12)) }
            } else if model.env.isMac {
                Label("Memória Unificada (Apple Silicon / Mac)", systemImage: "memorychip.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.accent)
                Text("Neste Mac a memória é integrada ao chip (Unified Memory) e compartilhada dinamicamente entre CPU, GPU e Neural Engine — não há slots DIMM removíveis.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            } else if let dmidecode = center.report?.tools?.first(where: { $0.id == "dmidecode" }), !dmidecode.installed {
                Text("Os detalhes de cada slot vêm do dmidecode, que não está instalado no host.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                Button { Task { await center.install([dmidecode], model) } } label: {
                    Label("Instalar dmidecode no host", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
            } else if center.report?.root == false {
                Text("Os detalhes de cada slot (fabricante, part number, velocidade, número de série) vêm das tabelas do firmware, que só o root lê.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
                Button { Task { await center.loadHardware(model, ask: true) } } label: {
                    Label("Ler com a senha do Linux", systemImage: "lock.open.fill")
                }
                .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
            } else if center.hardwareFailed {
                Text("O host não respondeu.").font(.system(size: 12)).foregroundStyle(Neon.amber)
                Button("Tentar de novo") { Task { await center.loadHardware(model) } }.buttonStyle(GlassButtonStyle())
            } else {
                Text("O firmware desta máquina não descreve os pentes de memória.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Hardware

struct HardwareSection: View {
    @ObservedObject var model: Model
    @ObservedObject var center: HardwareCenter
    var theme: Theme

    private var report: HardwareReport? { center.report }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let sidebarWidth = min(max(w * 0.20, 175), 240)
            let detailWidth = max(300, w - sidebarWidth - 12)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .bottom, spacing: 10) {
                    SectionHeader(kicker: model.env.name, title: "Hardware")
                    Spacer(minLength: 6)
                    CopiedBadge(text: center.copied)
                    accessChip
                    copyMenu
                    if center.loadingHardware { ProgressView().controlSize(.small) }
                    Button { Task { await center.loadHardware(model) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(GlassButtonStyle()).disabled(center.loadingHardware).help("Ler de novo")
                }
                summaryStrip(width: w).frame(height: 72)
                HStack(alignment: .top, spacing: 12) {
                    sidebar.pane(6).frame(width: sidebarWidth)
                    detail(width: detailWidth).pane(0).frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .task {
#if SNAPSHOT
            // Development renders: open on the requested category.
            if let wanted = ProcessInfo.processInfo.environment["HOMELAB_SNAP_CATEGORY"] { center.category = wanted }
#endif
            if center.report == nil || (center.hardwareLoadedAt.map { Date().timeIntervalSince($0) > 300 } ?? true) { await center.loadHardware(model) }
        }
        .onChange(of: model.environmentID) { _, _ in
            center.reset()
            Task { await center.loadHardware(model) }
        }
    }

    // MARK: Chrome

    @ViewBuilder private var accessChip: some View {
        if let report {
            if report.root {
                Label("Leitura completa", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Neon.green)
                    .padding(.horizontal, 10).padding(.vertical, 5).background(Capsule().fill(Color.black.opacity(0.28)))
                    .help(model.env.isMac ? "Leitura completa via system_profiler, sysctl e ioreg"
                                          : "Tabelas do firmware lidas como root: slots, BIOS e números de série incluídos")
            } else if !model.env.isMac && report.tools?.first(where: { $0.id == "dmidecode" })?.installed != false {
                Button { Task { await center.loadHardware(model, ask: true) } } label: {
                    Label("Ler firmware com senha", systemImage: "lock.fill")
                }
                .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
                .help("Slots de memória, BIOS e números de série precisam de root no host")
            }
        }
    }

    private var copyMenu: some View {
        Menu {
            ForEach(CopyFormat.allCases) { format in
                Button("Copiar tudo como \(format.title)") { center.copyAll(format, host: report?.summary?.hostname ?? model.env.name) }
            }
        } label: {
            Label("Copiar tudo", systemImage: "doc.on.doc.fill")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.15)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.25)))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(report == nil)
    }

    @ViewBuilder private func summaryStrip(width: CGFloat) -> some View {
        let s = report?.summary
        let cores = s?.cores.map { "\($0) núcleos · \(s?.threads ?? 0) threads" }
        let memory = s?.memoryGB.map { String(format: "%.0f GB", $0) + ((s?.memoryType ?? "").isEmpty ? "" : " " + (s?.memoryType ?? "")) }
        let brand = center.modules.first(where: \.installed)?.brand
        let slots = (s?.memorySlots ?? 0) > 0 ? [brand, "\(s?.memorySticks ?? 0) de \(s?.memorySlots ?? 0) slots"].compactMap { $0 }.joined(separator: " · ") : (model.env.isMac ? "Memória Unificada" : nil)
        let tiles = HStack(spacing: 10) {
            summaryTile("cpu", model.env.isMac ? "Chip" : "Processador", shortCPU(s?.cpu), cores, target: "cpu")
            summaryTile("memorychip", "Memória", memory, slots, target: "memory")
            summaryTile("display", "Gráficos", s?.gpu, report?.sections.first { $0.id == "gpu" }?.groups.first?.rows
                            .first { $0.label == "Fabricante da placa" }.map { "placa " + $0.value }, target: "gpu")
            summaryTile("internaldrive", "Armazenamento", s?.storage, s?.disks.map { "\($0) disco(s)" }, target: "storage")
            summaryTile("desktopcomputer", model.env.isMac ? "Modelo" : "Placa-mãe", s?.product ?? s?.board, s?.os, target: "system")
        }
        if width < 920 {
            ScrollView(.horizontal, showsIndicators: false) {
                tiles.frame(minWidth: 880)
            }
        } else {
            tiles
        }
    }

    private func shortCPU(_ name: String?) -> String? {
        name?.replacingOccurrences(of: " Processor", with: "").replacingOccurrences(of: #" \d+-Core"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "(R)", with: "").replacingOccurrences(of: "(TM)", with: "")
    }

    private func summaryTile(_ icon: String, _ title: String, _ value: String?, _ note: String?, target: String) -> some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { center.category = target } } label: {
            HStack(spacing: 10) {
                IconTile(icon: icon, theme: theme, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
                    Text(value ?? "—").font(.system(size: 14, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                    if let note { Text(note).font(.system(size: 10.5)).foregroundStyle(theme.accent).lineLimit(1).minimumScaleFactor(0.8) }
                }
                Spacer(minLength: 0)
            }
            .pane(11)
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(theme.accent.opacity(center.category == target ? 0.7 : 0), lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbPressStyle())
        .accessibilityLabel(title + ": " + (value ?? "desconhecido"))
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if let upgrades = report?.upgrades, !upgrades.isEmpty {
                    sidebarItem(id: HardwareCenter.upgrades, icon: "arrow.up.forward.circle.fill", title: "Upgrades",
                                detail: "\(upgrades.flatMap(\.advice).filter { $0.level != "tip" }.count) recomendações", warn: false)
                    Divider().overlay(Color.white.opacity(0.12)).padding(.vertical, 4)
                }
                ForEach(report?.sections ?? []) { section in
                    sidebarItem(id: section.id, icon: section.icon, title: section.title, detail: section.summary ?? "", warn: false)
                }
                if report != nil {
                    Divider().overlay(Color.white.opacity(0.12)).padding(.vertical, 4)
                    sidebarItem(id: HardwareCenter.tools, icon: "wrench.and.screwdriver.fill", title: "Ferramentas do host",
                                detail: center.missingTools.isEmpty ? "tudo instalado" : "\(center.missingTools.count) faltando",
                                warn: !center.missingTools.isEmpty)
                }
            }
            .padding(4)
        }
        .scrollIndicators(.never)
    }

    private func sidebarItem(id: String, icon: String, title: String, detail: String, warn: Bool) -> some View {
        let selected = center.category == id
        return Button { withAnimation(.easeOut(duration: 0.2)) { center.category = id } } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold)).frame(width: 20)
                    .foregroundStyle(selected ? theme.accent : .white.opacity(0.8))
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 12.5, weight: selected ? .semibold : .medium)).lineLimit(1)
                    if !detail.isEmpty {
                        Text(detail).font(.system(size: 10)).foregroundStyle(warn ? Neon.amber : .white.opacity(0.55)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(selected ? 0.16 : 0.0001)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Detail

    @ViewBuilder private func detail(width: CGFloat) -> some View {
        if let report {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if center.category == HardwareCenter.tools {
                        ToolsPanel(model: model, center: center, theme: theme)
                    } else if center.category == HardwareCenter.upgrades, let upgrades = report.upgrades {
                        UpgradesPanel(cards: upgrades, host: report.summary?.hostname ?? model.env.name, center: center, theme: theme)
                    } else if let section = report.category(center.category) ?? report.sections.first {
                        categoryHeader(section)
                        extras(section, report)
                        let columns = (section.groups.count == 1 || section.id == "usb" || width < 600) ? 1 : 2
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columns),
                                  alignment: .leading, spacing: 12) {
                            ForEach(Array(section.groups.enumerated()), id: \.offset) { index, group in
                                groupCard(group, key: section.id + "#\(index)")
                            }
                        }
                    }
                    if let errors = report.errors, !errors.isEmpty {
                        Label("Partes que o host não conseguiu ler: " + errors.joined(separator: "; "), systemImage: "exclamationmark.triangle")
                            .font(.system(size: 10.5)).foregroundStyle(Neon.amber)
                    }
                }
                .padding(16)
            }
            .scrollIndicators(.automatic)
        } else {
            VStack(spacing: 10) {
                if center.hardwareFailed {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26)).foregroundStyle(Neon.amber)
                    Text(model.env.isLocalMac ? "O script local não respondeu." : "O host não respondeu por SSH.").font(.system(size: 13))
                    Button("Tentar de novo") { Task { await center.loadHardware(model) } }.buttonStyle(GlassButtonStyle())
                } else {
                    ProgressView()
                    Text("Lendo o hardware de \(model.env.name)…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func categoryHeader(_ section: HardwareCategory) -> some View {
        HStack(spacing: 12) {
            IconTile(icon: section.icon, theme: theme, size: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text(section.title).font(.system(size: 20, weight: .bold, design: .rounded))
                if let summary = section.summary, !summary.isEmpty {
                    Text(summary).font(.system(size: 12)).foregroundStyle(.white.opacity(0.65)).textSelection(.enabled)
                }
            }
            Spacer()
            Menu {
                ForEach(CopyFormat.allCases.filter { $0 != .json }) { format in
                    Button("Copiar como \(format.title)") { center.copy(hardwareText(section, format: format), label: section.title.lowercased()) }
                }
            } label: { Label("Copiar seção", systemImage: "doc.on.doc") }
            .menuStyle(.button).buttonStyle(GlassButtonStyle()).menuIndicator(.hidden).fixedSize()
        }
    }

    @ViewBuilder private func extras(_ section: HardwareCategory, _ report: HardwareReport) -> some View {
        switch section.id {
        case "cpu":
            if let freqs = report.cpuFrequencies, !freqs.isEmpty { ThreadFrequencies(values: freqs, maximum: report.cpuMaxMHz, theme: theme) }
        case "memory":
            if !center.modules.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let advice = memorySpeedAdvice(center.modules) {
                        Label(advice, systemImage: "speedometer").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Neon.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    MemoryBoardView(modules: center.modules, selected: $center.selectedSlot, theme: theme, height: 150)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
            } else {
                ModulesUnavailable(model: model, center: center, theme: theme).frame(height: 90)
            }
        case "sensors":
            if let sensors = report.sensors, !sensors.isEmpty { SensorGauges(readings: sensors, theme: theme) }
        default:
            EmptyView()
        }
    }

    private func groupCard(_ group: HardwareGroup, key: String) -> some View {
        let collapsible = group.collapsed == true
        let open = !collapsible || center.expanded.contains(key)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let icon = group.icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent) }
                Text(group.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                if let subtitle = group.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer(minLength: 4)
                if collapsible {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if open { center.expanded.remove(key) } else { center.expanded.insert(key) }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(open ? "ocultar" : "\(group.rows.count) itens").font(.system(size: 10.5))
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                        }
                        .foregroundStyle(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
                if !group.rows.isEmpty {
                    Button { center.copy(hardwareText(group), label: group.title.lowercased()) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6)).help("Copiar este bloco")
                        .accessibilityLabel("Copiar " + group.title)
                }
            }
            if let badges = group.badges, !badges.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(badges, id: \.self) { badge in
                        Text(badge).font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(theme.accent.opacity(0.22)))
                            .overlay(Capsule().strokeBorder(theme.accent.opacity(0.5)))
                    }
                }
            }
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                        CopyableRow(row: row, labelWidth: group.rows.map(\.label.count).max().map { min(CGFloat($0) * 6.6 + 6, 170) } ?? 150) { value, label in
                            center.copy(value, label: label.lowercased())
                        }
                    }
                }
            }
            if group.rows.isEmpty && (group.subtitle ?? "").isEmpty {
                Text("—").font(.system(size: 12)).foregroundStyle(.white.opacity(0.4))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
    }
}

/// The current clock of each CPU thread, as a row of bars against the maximum.
struct ThreadFrequencies: View {
    var values: [Double]
    var maximum: Double?
    var theme: Theme

    var body: some View {
        let top = max(maximum ?? 0, values.max() ?? 1)
        let average = values.reduce(0, +) / Double(max(values.count, 1))
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CardTitle(title: "Frequência por thread", detail: "agora")
                Spacer()
                Text(String(format: "média %.2f GHz · máx. %.2f GHz", average / 1000, top / 1000))
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.65)).monospacedDigit()
            }
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    VStack(spacing: 3) {
                        Text(String(format: "%.1f", value / 1000)).font(.system(size: 9, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(.white.opacity(0.8))
                        GeometryReader { geo in
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(LinearGradient(colors: [theme.accent, theme.glow], startPoint: .top, endPoint: .bottom))
                                    .frame(height: max(3, geo.size.height * CGFloat(value / top)))
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.06)))
                        Text("\(index)").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
            .frame(height: 74)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "Frequência média %.2f gigahertz em %d threads", average / 1000, values.count))
    }
}

struct SensorGauges: View {
    var readings: [SensorReading]
    var theme: Theme

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10) {
            ForEach(Array(readings.enumerated()), id: \.offset) { _, reading in
                let hot = reading.kind == "temp" && reading.value >= (reading.critical.map { $0 - 10 } ?? 80)
                VStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.1), lineWidth: 6)
                        Circle().trim(from: 0, to: max(0.02, reading.fraction))
                            .stroke(hot ? AnyShapeStyle(Neon.red) : AnyShapeStyle(AngularGradient(colors: [theme.accent, theme.glow, theme.accent], center: .center)),
                                    style: StrokeStyle(lineWidth: 6, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: -1) {
                            Text(reading.valueText).font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                            Text(reading.unit).font(.system(size: 9)).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .frame(width: 58, height: 58)
                    Text(reading.label).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Text(reading.chip).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                .padding(.vertical, 10).frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The host-side tools the reports rely on, with install and upgrade through apt.
struct ToolsPanel: View {
    @ObservedObject var model: Model
    @ObservedObject var center: HardwareCenter
    var theme: Theme

    var body: some View {
        let tools = center.report?.tools ?? []
        let missing = tools.filter { !$0.installed }
        let upgradable = tools.filter { $0.upgradable == true }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                IconTile(icon: "wrench.and.screwdriver.fill", theme: theme, size: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.env.isMac ? "Ferramentas Homebrew" : "Ferramentas do host").font(.system(size: 20, weight: .bold, design: .rounded))
                    Text(model.env.isMac
                         ? "Instaladas pelo Homebrew neste Mac. Só as fórmulas desta lista podem ser instaladas por aqui."
                         : "Instaladas pelo apt do host com sudo. Só os pacotes desta lista podem ser instalados por aqui.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                if !missing.isEmpty || !upgradable.isEmpty {
                    Button { Task { await center.install(missing + upgradable, model) } } label: {
                        Label(missing.isEmpty ? "Atualizar \(upgradable.count)" : "Instalar o que falta (\(missing.count + upgradable.count))",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
                }
            }
            if let busy = model.busyAction {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(busy + "…").font(.system(size: 12)) }
                    .foregroundStyle(.white.opacity(0.8))
            }
            ForEach(tools) { tool in
                HStack(spacing: 12) {
                    Image(systemName: tool.installed ? (tool.upgradable == true ? "arrow.up.circle.fill" : "checkmark.circle.fill") : "arrow.down.circle")
                        .font(.system(size: 20)).foregroundStyle(tool.installed ? (tool.upgradable == true ? Neon.amber : Neon.green) : .white.opacity(0.5))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(tool.package).font(.system(size: 13, weight: .semibold, design: .monospaced))
                            if tool.package != tool.id { Text(tool.id).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)) }
                        }
                        Text(tool.purpose).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.7))
                        Text(versionText(tool)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if !tool.installed {
                        Button("Instalar") { Task { await center.install([tool], model) } }
                            .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
                    } else if tool.upgradable == true {
                        Button("Atualizar") { Task { await center.install([tool], model) } }
                            .buttonStyle(GlassButtonStyle()).disabled(model.busyAction != nil)
                    } else {
                        Text("em dia").font(.system(size: 11, weight: .medium)).foregroundStyle(Neon.green)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
            }
            if tools.contains(where: { $0.package == "lm-sensors" && $0.installed }) {
                Label("Para ver ventoinhas e tensões da placa-mãe, rode uma vez no host: sudo sensors-detect --auto e reinicie.",
                      systemImage: "info.circle").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private func versionText(_ tool: HardwareTool) -> String {
        let installed = tool.version.flatMap { $0.isEmpty ? nil : $0 }
        let candidate = tool.candidate.flatMap { $0.isEmpty ? nil : $0 }
        switch (installed, candidate) {
        case let (i?, c?) where tool.upgradable == true: return "instalado \(i) → disponível \(c)"
        case let (i?, _): return "instalado \(i)"
        case let (nil, c?): return tool.installed ? (model.env.isMac ? "presente fora do Homebrew" : "presente fora do apt") : "disponível \(c)"
        default: return tool.installed ? "presente" : "não encontrado nos repositórios"
        }
    }
}

/// What can be bought for this machine: current parts, what the board accepts, and advice with search links.
struct UpgradesPanel: View {
    var cards: [UpgradeCard]
    var host: String
    @ObservedObject var center: HardwareCenter
    var theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconTile(icon: "arrow.up.forward.circle.fill", theme: theme, size: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Upgrades").font(.system(size: 20, weight: .bold, design: .rounded))
                    Text("Marcas e modelos das peças atuais, o que a placa aceita e o que vale comprar.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                Button { center.copy(upgradeText(cards, host: host), label: "lista de upgrades") } label: {
                    Label("Copiar lista", systemImage: "doc.on.doc")
                }
                .buttonStyle(GlassButtonStyle())
            }
            ForEach(cards) { card in cardView(card) }
            Text("Sugestões geradas a partir do que o host informa; confira a lista de compatibilidade (QVL) do fabricante da placa antes de comprar.")
                .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5))
        }
    }

    private func cardView(_ card: UpgradeCard) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: card.icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
                Text(card.title).font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer()
                Button { center.copy(upgradeText([card], host: host), label: card.title.lowercased()) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6)).help("Copiar este bloco")
            }
            HStack(alignment: .top, spacing: 14) {
                column("Hoje", card.current)
                column("O que a placa aceita", card.facts)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(card.advice.enumerated()), id: \.offset) { _, advice in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: advice.level == "warn" ? "exclamationmark.triangle.fill" : (advice.level == "good" ? "checkmark.seal.fill" : "lightbulb.fill"))
                            .font(.system(size: 11)).foregroundStyle(advice.level == "warn" ? Neon.amber : (advice.level == "good" ? Neon.green : theme.accent))
                        Text(advice.text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
            if !card.shopping.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(Array(card.shopping.enumerated()), id: \.offset) { _, item in
                        Menu {
                            ForEach(ShoppingSite.allCases) { site in
                                Button("Buscar no " + site.title) { if let url = site.url(item.query) { NSWorkspace.shared.open(url) } }
                            }
                            Divider()
                            Button("Copiar \"\(item.query)\"") { center.copy(item.query, label: item.title) }
                        } label: {
                            Label(item.title, systemImage: "cart.fill").font(.system(size: 11.5, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(theme.accent.opacity(0.2)))
                                .overlay(Capsule().strokeBorder(theme.accent.opacity(0.5)))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("Buscar \"\(item.query)\"")
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
    }

    private func column(_ title: String, _ rows: [HardwareRow]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased()).font(.system(size: 9.5, weight: .semibold)).kerning(1).foregroundStyle(.white.opacity(0.5))
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                CopyableRow(row: row, labelWidth: 120) { value, label in center.copy(value, label: label.lowercased()) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
