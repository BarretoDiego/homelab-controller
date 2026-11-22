import AppKit
import SwiftUI

// Manutenção & Pacotes: CleanMyMac-style Smart Cleanup, cross-host package manager
// (brew, mise, npm, apt) and one-click system maintenance tasks for both macOS and Linux.

private func maintenanceSymbol(_ name: String, fallback: String) -> String {
    NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil ? name : fallback
}

private func formatCleanupSize(_ megabytes: Double) -> String {
    if megabytes > 0 && megabytes < 1 { return "< 1 MB" }
    return formatMemory(max(0, megabytes))
}

private func agentDefaultIcon(_ kind: String) -> String {
    switch kind.lowercased() {
    case "app": return "macwindow"
    case "service": return "server.rack"
    default: return "terminal.fill"
    }
}

private func agentKindLabel(_ kind: String) -> String {
    switch kind.lowercased() {
    case "cli": return "CLI"
    case "app": return "App"
    case "service": return "Serviço"
    default: return kind
    }
}

private func agentAccentColor(_ accent: String?, fallback: Color) -> Color {
    guard let raw = accent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
        return fallback
    }
    switch raw {
    case "cyan", "sky": return Neon.cyan
    case "violet", "purple", "indigo": return Neon.violet
    case "green", "emerald", "mint": return Neon.green
    case "amber", "orange", "yellow": return Neon.amber
    case "red", "rose", "pink": return Neon.red
    case "blue": return Color(red: 0.35, green: 0.68, blue: 1.0)
    case "teal": return Color(red: 0.25, green: 0.90, blue: 0.82)
    case "white", "gray", "grey": return Color.white.opacity(0.88)
    default:
        var hexStr = raw
        if hexStr.hasPrefix("#") { hexStr.removeFirst() }
        else if hexStr.hasPrefix("0x") { hexStr.removeFirst(2) }
        if hexStr.count == 6, let hex = UInt32(hexStr, radix: 16) {
            return Color(
                red: Double((hex >> 16) & 0xFF) / 255.0,
                green: Double((hex >> 8) & 0xFF) / 255.0,
                blue: Double(hex & 0xFF) / 255.0
            )
        }
        return fallback
    }
}

private let chatTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()

@MainActor
final class MaintenanceCenter: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case cleanup, deep, packages, tasks, agents
        var id: String { rawValue }
        var title: String {
            switch self {
            case .cleanup: return "Limpeza Inteligente"
            case .deep: return "Análise Profunda"
            case .packages: return "Pacotes"
            case .tasks: return "Manutenção"
            case .agents: return "Agentes IA"
            }
        }
        var icon: String {
            switch self {
            case .cleanup: return "sparkles"
            case .deep: return "chart.bar.doc.horizontal"
            case .packages: return "shippingbox.fill"
            case .tasks: return "wrench.and.screwdriver.fill"
            case .agents: return "brain.head.profile"
            }
        }
    }

    enum PackageFilter: String, CaseIterable, Identifiable {
        case all, outdated
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "Todos"
            case .outdated: return "Desatualizados"
            }
        }
    }

    @Published var tab: Tab = .cleanup
    /// Análise Profunda keeps one state per environment and is not cleared by `reset()`.
    let deep = DeepAnalysisCenter()
    /// Android phones on this Mac's adb (local Mac only).
    let android = AndroidCenter()
    /// The job shown in the console (agent ≥ 2.2), recent jobs of this environment's agent.
    @Published var job: JobRun?
    @Published var consoleExpanded = true
    @Published var recentJobs: [JobSummary] = []
    @Published var jobsAvailable = false
    @Published var scan: CleanupScan?
    @Published var scanning = false
    @Published var scanFailed = false
    @Published var selectedIDs: Set<String> = []
    @Published var cleaning = false
    @Published var runningTaskID: String?
    @Published var lastFreedMB: Double?

    @Published var packages: PackageReport?
    @Published var loadingPackages = false
    @Published var packagesFailed = false
    @Published var selectedManagerID: String = ""
    @Published var packageFilter: PackageFilter = .all
    @Published var search: String = ""
    @Published var installName: String = ""

    @Published var acting: String?
    @Published var actingPackageID: String?
    @Published var message: (text: String, isError: Bool)?
    @Published var liveOutput: String?
    @Published var loadedTabs: Set<Tab> = []

    @Published var agents: [AIAgentInfo] = []
    @Published var agentsLoading = false
    @Published var agentsFailed = false
    @Published var selectedAgentID: String?
    @Published var agentFilterInstalled = false
    @Published var actingAgentID: String?
    @Published var promptCwd: String = ""
    @Published var promptInput: String = ""
    @Published var promptRunning = false
    @Published var activePrompt: String?
    @Published var chatLog: [AgentChatEntry] = []

    var categories: [CleanupCategory] { scan?.categories ?? [] }
    var tasks: [MaintenanceTask] { scan?.maintenance ?? [] }
    var topFolders: [HeavyFolder] { scan?.topFolders ?? [] }
    var selectedCategories: [CleanupCategory] { categories.filter { selectedIDs.contains($0.id) } }
    var selectedReclaimableMB: Double { selectedCategories.reduce(0) { $0 + max(0, $1.sizeMB) } }
    var totalReclaimableMB: Double {
        max(scan?.totalReclaimableMB ?? 0, categories.reduce(0) { $0 + max(0, $1.sizeMB) })
    }
    var safeCategoryIDs: Set<String> { Set(categories.filter(\.safe).map(\.id)) }
    var managers: [PackageManagerInfo] { packages?.managers ?? [] }
    var activeManager: PackageManagerInfo? {
        managers.first { $0.id == selectedManagerID } ?? managers.first
    }
    var visiblePackages: [PackageItem] {
        filterPackages(activeManager?.items ?? [], outdatedOnly: packageFilter == .outdated, search: search)
    }
    var visibleAgents: [AIAgentInfo] {
        filterAIAgents(agents, installedOnly: agentFilterInstalled)
    }
    var installedAgents: [AIAgentInfo] { agents.filter(\.installed) }
    var updatableAgents: [AIAgentInfo] { agents.filter { $0.installed && $0.canUpdate == true } }
    var selectedAgent: AIAgentInfo? {
        agents.first { $0.id == selectedAgentID } ?? visibleAgents.first ?? agents.first
    }

    func reset() {
        scan = nil; scanning = false; scanFailed = false; selectedIDs = []
        cleaning = false; runningTaskID = nil; lastFreedMB = nil
        packages = nil; loadingPackages = false; packagesFailed = false
        selectedManagerID = ""; packageFilter = .all; search = ""; installName = ""
        acting = nil; actingPackageID = nil; message = nil; liveOutput = nil
        agents = []; agentsLoading = false; agentsFailed = false
        selectedAgentID = nil; agentFilterInstalled = false; actingAgentID = nil
        promptCwd = ""; promptInput = ""; promptRunning = false; activePrompt = nil; chatLog = []
        loadedTabs = []
        job = nil; recentJobs = []; jobsAvailable = false; consoleExpanded = true
        android.reset()
    }

    func ensureLoaded(_ model: Model) async {
        switch tab {
        case .cleanup, .tasks:
            if scan == nil && !scanning { await scan(model) }
        case .packages:
            if packages == nil && !loadingPackages { await loadPackages(model) }
        case .deep:
            break   // DeepAnalysisTab loads its own data from the node's agent.
        case .agents:
            if agents.isEmpty && !agentsLoading && !loadedTabs.contains(.agents) {
                await loadAgents(model)
            }
        }
    }

    func toggleCategory(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    func selectSafe() {
        selectedIDs = safeCategoryIDs
    }

    func selectAllCategories() {
        selectedIDs = Set(categories.map(\.id))
    }

    func clearSelection() {
        selectedIDs = []
    }

    func scan(_ model: Model) async {
        guard !scanning else { return }
        scanning = true
        scanFailed = false
        defer { scanning = false }
        let envID = model.environmentID
        let result: CleanupScan? = await model.host("cleanup-scan", timeout: 90)
        guard envID == model.environmentID else { return }
        if let result {
            scan = result
            selectedIDs = Set(result.categories.filter(\.safe).map(\.id))
            loadedTabs.insert(.cleanup)
            loadedTabs.insert(.tasks)
            scanFailed = false
        } else if scan == nil {
            scanFailed = true
        }
    }

    func loadPackages(_ model: Model) async {
        guard !loadingPackages else { return }
        loadingPackages = true
        packagesFailed = false
        defer { loadingPackages = false }
        let envID = model.environmentID
        let result: PackageReport? = await model.host("packages", timeout: 90)
        guard envID == model.environmentID else { return }
        if let result {
            packages = result
            if !result.managers.contains(where: { $0.id == selectedManagerID }) {
                selectedManagerID = result.managers.first?.id ?? ""
            }
            loadedTabs.insert(.packages)
            packagesFailed = false
        } else if packages == nil {
            packagesFailed = true
        }
    }

    func runSelectedCleanup(_ model: Model) async {
        let ids = categories.filter { selectedIDs.contains($0.id) }.map(\.id)
        guard !ids.isEmpty, !cleaning, acting == nil else { return }
        cleaning = true
        acting = "Limpando selecionados"
        defer { cleaning = false; acting = nil }

        let envID = model.environmentID
        let params: [String: Any] = ["ids": ids]
        let action: LongActionResult<CleanupResult> = await longAction(model, label: "Limpeza inteligente", command: "cleanup-run",
                                                                       params: params, timeout: 300) { $0.auth }
        let result = action.value
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty && action.run == nil { liveOutput = trimmed }
            if result.ok {
                lastFreedMB = result.freedMB
                let text = result.freedMB.flatMap { $0 > 0 ? "Limpeza concluída · \(formatMemory($0)) liberados." : nil }
                    ?? "Limpeza concluída."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
            } else {
                let text = "Limpeza falhou: " + (action.run?.failureSummary ?? (trimmed.isEmpty ? "sem detalhes" : trimmed))
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else {
            let text = action.run.map { "Limpeza: " + $0.failureSummary } ?? "Limpeza: o host não respondeu."
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        }
        await scan(model)
        await model.refresh()
    }

    func runMaintenanceTask(_ task: MaintenanceTask, _ model: Model) async {
        guard acting == nil, !cleaning else { return }
        runningTaskID = task.id
        acting = task.title
        defer { runningTaskID = nil; acting = nil }

        let envID = model.environmentID
        let params: [String: Any] = ["maintenanceId": task.id]
        let action: LongActionResult<CleanupResult> = await longAction(model, label: task.title, command: "cleanup-run",
                                                                       params: params, timeout: 300,
                                                                       sudoFirst: task.needsSudo == true) { $0.auth }
        let result = action.value
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let freedSuffix = result.freedMB.flatMap { $0 > 0 ? " (\(formatMemory($0)) liberados)" : nil } ?? ""
            if action.run == nil {
                liveOutput = "$ \(task.title)\n" + (trimmed.isEmpty ? (result.ok ? "Concluído\(freedSuffix)." : "Falhou sem detalhes.") : trimmed)
            }
            if result.ok {
                let text = "\(task.title): concluído\(freedSuffix)."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
            } else {
                let text = "\(task.title) falhou: " + (action.run?.failureSummary ?? (trimmed.isEmpty ? "sem detalhes" : trimmed))
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else if let run = action.run {
            message = ("\(task.title): " + run.failureSummary, true)
        } else {
            liveOutput = "$ \(task.title)\nO host não respondeu."
            message = ("\(task.title): o host não respondeu.", true)
        }
        await scan(model)
        await model.refresh()
    }

    func runPackageAction(manager: String, action: String, name: String? = nil,
                          label: String, itemID: String? = nil, _ model: Model) async {
        guard acting == nil, !cleaning else { return }
        acting = label
        actingPackageID = itemID
        defer { acting = nil; actingPackageID = nil }

        let envID = model.environmentID
        var params: [String: Any] = ["manager": manager, "action": action]
        if let name, !name.isEmpty { params["name"] = name }
        let timeout: TimeInterval = action == "upgrade-all" ? 600 : 300

        let run: LongActionResult<ActionResult> = await longAction(model, label: label, command: "package-action",
                                                                   params: params, timeout: timeout,
                                                                   sudoFirst: manager == "apt") { $0.auth }
        let result = run.value
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty && run.run == nil { liveOutput = "$ \(label)\n" + trimmed }
            if result.ok {
                if action == "install" { installName = "" }
                let text = "\(label): concluído."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
            } else {
                let lastLine = trimmed.split(separator: "\n").last.map(String.init) ?? ""
                let text = "\(label) falhou: " + (run.run?.failureSummary ?? (lastLine.isEmpty ? "sem detalhes" : lastLine))
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else if let job = run.run {
            let text = "\(label): " + job.failureSummary
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        } else {
            message = ("\(label): o host não respondeu.", true)
        }
        await loadPackages(model)
        if action == "cleanup" || action == "prune", scan != nil {
            await scan(model)
        }
    }

    // MARK: - AI Agents Actions

    func loadAgents(_ model: Model) async {
        guard !agentsLoading else { return }
        agentsLoading = true
        agentsFailed = false
        defer { agentsLoading = false }
        let envID = model.environmentID
        let result: AIAgentReport? = await model.host("ai-agents", timeout: 45)
        guard envID == model.environmentID else { return }
        if let result {
            agents = result.agents
            if promptCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                promptCwd = result.defaultCwd ?? model.status?.home ?? ""
            }
            if selectedAgentID == nil || !result.agents.contains(where: { $0.id == selectedAgentID }) {
                selectedAgentID = result.agents.first(where: { $0.installed && $0.canRunPrompt == true })?.id
                    ?? result.agents.first(where: \.installed)?.id
                    ?? result.agents.first?.id
            }
            loadedTabs.insert(.agents)
            agentsFailed = false
        } else if agents.isEmpty {
            agentsFailed = true
        }
    }

    func installAgent(_ agent: AIAgentInfo, _ model: Model) async {
        guard acting == nil, !cleaning, !promptRunning else { return }
        let label = "Instalar \(agent.name)"
        acting = label
        actingAgentID = agent.id
        defer { acting = nil; actingAgentID = nil }

        let envID = model.environmentID
        let params: [String: Any] = ["id": agent.id, "action": "install", "timeout": 300]
        let action: LongActionResult<AIAgentActionResult> = await longAction(
            model, label: label, command: "ai-agent-action", params: params, jobParams: ["timeout": 1800],
            timeout: 320) { _ in true }
        let result = action.value
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = [result.output, result.error]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !trimmed.isEmpty && action.run == nil { liveOutput = "$ \(label)\n" + trimmed }
            if result.ok {
                let ver = result.version.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                let text = "\(agent.name) instalado\(ver)."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
                selectedAgentID = agent.id
            } else {
                let detail = action.run?.failureSummary ?? result.error ?? trimmed.split(separator: "\n").last.map(String.init) ?? ""
                let text = "\(label) falhou" + (detail.isEmpty ? "." : ": " + detail)
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else {
            let text = action.run.map { "\(label): " + $0.failureSummary } ?? "\(label): o host não respondeu."
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        }
        await loadAgents(model)
    }

    func updateAgent(_ agent: AIAgentInfo, _ model: Model) async {
        guard acting == nil, !cleaning, !promptRunning else { return }
        let label = "Atualizar \(agent.name)"
        acting = label
        actingAgentID = agent.id
        defer { acting = nil; actingAgentID = nil }

        let envID = model.environmentID
        let params: [String: Any] = ["id": agent.id, "action": "update", "timeout": 300]
        let action: LongActionResult<AIAgentActionResult> = await longAction(
            model, label: label, command: "ai-agent-action", params: params, jobParams: ["timeout": 1800],
            timeout: 320) { _ in true }
        let result = action.value
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = [result.output, result.error]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !trimmed.isEmpty && action.run == nil { liveOutput = "$ \(label)\n" + trimmed }
            if result.ok {
                let ver = result.version.flatMap { $0.isEmpty ? nil : " → \($0)" } ?? ""
                let text = "\(agent.name) atualizado\(ver)."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
            } else {
                let detail = action.run?.failureSummary ?? result.error ?? trimmed.split(separator: "\n").last.map(String.init) ?? ""
                let text = "\(label) falhou" + (detail.isEmpty ? "." : ": " + detail)
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else {
            let text = action.run.map { "\(label): " + $0.failureSummary } ?? "\(label): o host não respondeu."
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        }
        await loadAgents(model)
    }

    func updateAllAgents(_ model: Model) async {
        let targets = updatableAgents
        guard !targets.isEmpty, acting == nil, !cleaning, !promptRunning else { return }
        defer { acting = nil; actingAgentID = nil }

        let envID = model.environmentID
        var succeeded = 0
        var failed: [String] = []
        var logs: [String] = []

        for (index, agent) in targets.enumerated() {
            guard envID == model.environmentID else { return }
            acting = "Atualizando \(agent.name) (\(index + 1)/\(targets.count))"
            actingAgentID = agent.id
            let params: [String: Any] = ["id": agent.id, "action": "update", "timeout": 300]
            let action: LongActionResult<AIAgentActionResult> = await longAction(
                model, label: "Atualizar \(agent.name)", command: "ai-agent-action", params: params,
                jobParams: ["timeout": 1800], timeout: 320) { _ in true }
            let result = action.value
            guard envID == model.environmentID else { return }

            if let result, result.ok {
                succeeded += 1
                let ver = result.version.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                logs.append("✓ \(agent.name)\(ver)")
            } else {
                failed.append(agent.name)
                let reason = action.run.flatMap { $0.succeeded ? nil : $0.failureSummary }
                    ?? result?.error ?? result?.output?.split(separator: "\n").last.map(String.init) ?? "sem resposta"
                logs.append("✗ \(agent.name): \(reason)")
            }
        }

        if !logs.isEmpty {
            liveOutput = "$ Atualizar todos os agentes\n" + logs.joined(separator: "\n")
        }
        if failed.isEmpty {
            let text = "\(succeeded) agente(s) atualizado(s) com sucesso."
            message = (text, false)
            model.notice = Model.Notice(text: text, isError: false)
        } else {
            let text = "Atualizados \(succeeded)/\(targets.count). Falharam: \(failed.joined(separator: ", "))."
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        }
        await loadAgents(model)
    }

    func launchAgent(_ agent: AIAgentInfo, _ model: Model) async {
        guard acting == nil, !cleaning else { return }
        let label = "Abrir \(agent.name)"
        acting = label
        actingAgentID = agent.id
        defer { acting = nil; actingAgentID = nil }

        let envID = model.environmentID
        var params: [String: Any] = ["id": agent.id, "action": "launch"]
        let cwd = promptCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cwd.isEmpty { params["cwd"] = cwd }
        let result: AIAgentActionResult? = await model.host("ai-agent-action", params, timeout: 30)
        guard envID == model.environmentID else { return }

        if let result {
            let trimmed = [result.output, result.error]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !trimmed.isEmpty && !result.ok { liveOutput = "$ \(label)\n" + trimmed }
            if result.ok {
                let text = "\(agent.name) iniciado em \(model.env.name)."
                message = (text, false)
                model.notice = Model.Notice(text: text, isError: false)
            } else {
                let detail = result.error ?? trimmed
                let text = "\(label) falhou" + (detail.isEmpty ? "." : ": " + detail)
                message = (text, true)
                model.notice = Model.Notice(text: text, isError: true)
            }
        } else {
            let text = "\(label): o host não respondeu."
            message = (text, true)
            model.notice = Model.Notice(text: text, isError: true)
        }
        await loadAgents(model)
    }

    func sendPrompt(_ model: Model) async {
        guard let agent = selectedAgent, agent.installed, agent.canRunPrompt != false else { return }
        let trimmedPrompt = promptInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty, !promptRunning, acting == nil, !cleaning else { return }

        promptRunning = true
        activePrompt = trimmedPrompt
        acting = "Consultando \(agent.name)"
        promptInput = ""
        defer {
            promptRunning = false
            activePrompt = nil
            acting = nil
        }

        let envID = model.environmentID
        var params: [String: Any] = [
            "id": agent.id,
            "action": "prompt",
            "prompt": trimmedPrompt,
            "timeout": 120
        ]
        let cwd = promptCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cwd.isEmpty { params["cwd"] = cwd }

        let result: AIAgentActionResult? = await model.host("ai-agent-action", params, timeout: 135)
        guard envID == model.environmentID else { return }

        if let result {
            let combined = [result.output, result.error]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let responseText = combined.isEmpty
                ? (result.ok ? "(sem saída)" : "O agente retornou erro sem detalhes.")
                : combined
            chatLog.append(AgentChatEntry(
                agentID: agent.id,
                agentName: agent.name,
                prompt: trimmedPrompt,
                response: responseText,
                ok: result.ok,
                durationMs: result.durationMs
            ))
            if !result.ok {
                let errLine = result.error ?? responseText.split(separator: "\n").first.map(String.init) ?? "falha"
                message = ("\(agent.name): \(errLine)", true)
            }
        } else {
            chatLog.append(AgentChatEntry(
                agentID: agent.id,
                agentName: agent.name,
                prompt: trimmedPrompt,
                response: "O host não respondeu dentro do limite de 120s.",
                ok: false,
                durationMs: nil
            ))
            message = ("\(agent.name): o host não respondeu.", true)
        }
    }
}

// MARK: - Maintenance Section

struct MaintenanceSection: View {
    @ObservedObject var model: Model
    @ObservedObject var center: MaintenanceCenter
    var theme: Theme
    var openFolder: (String) -> Void

    private var busy: Bool {
        center.cleaning || center.acting != nil || center.promptRunning || model.busyAction != nil
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            VStack(alignment: .leading, spacing: 12) {
                header(width: w)
                statusStrip
                if let job = center.job, center.tab != .deep {
                    JobConsoleCard(run: job, center: center, model: model, theme: theme,
                                   maxHeight: min(260, max(80, geo.size.height * 0.28)))
                }
                Group {
                    switch center.tab {
                    case .cleanup: cleanupTab(width: w, height: geo.size.height)
                    case .deep:
                        DeepAnalysisTab(env: model.env, reportedTailscaleIP: model.status?.metrics?.tailscaleIP,
                                        token: { model.readAgentToken() }, center: center.deep, theme: theme, width: w)
                    case .packages: packagesTab(width: w)
                    case .tasks: tasksTab(width: w)
                    case .agents: agentsTab(width: w)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: center.tab) { await center.ensureLoaded(model) }
        .task(id: model.environmentID) { await center.checkJobs(model) }
        .onChange(of: model.environmentID) {
            center.reset()
            Task { await center.ensureLoaded(model) }
        }
    }

    // MARK: Header & status

    @ViewBuilder private func header(width: CGFloat) -> some View {
        if width < 1080 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .bottom) {
                    SectionHeader(kicker: model.env.name, title: "Manutenção")
                    Spacer(minLength: 8)
                    if center.jobsAvailable { RecentJobsButton(center: center, model: model) }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    PillTabs(items: MaintenanceCenter.Tab.allCases, selection: $center.tab,
                             title: \.title, icon: \.icon, accent: theme.accent)
                }
            }
        } else {
            HStack(alignment: .center, spacing: 14) {
                SectionHeader(kicker: model.env.name, title: "Manutenção")
                Spacer(minLength: 8)
                if center.jobsAvailable { RecentJobsButton(center: center, model: model) }
                PillTabs(items: MaintenanceCenter.Tab.allCases, selection: $center.tab,
                         title: \.title, icon: \.icon, accent: theme.accent)
            }
        }
    }

    @ViewBuilder private var statusStrip: some View {
        if center.message != nil || center.acting != nil || center.scanning || center.loadingPackages || center.agentsLoading {
            HStack(spacing: 10) {
                if let acting = center.acting {
                    ProgressView().controlSize(.small)
                    Text(acting + "…").font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent).lineLimit(1)
                } else if center.scanning {
                    ProgressView().controlSize(.small)
                    Text("Analisando arquivos, caches e tarefas em \(model.env.name)…")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                } else if center.loadingPackages {
                    ProgressView().controlSize(.small)
                    Text("Consultando gerenciadores de pacotes em \(model.env.name)…")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                } else if center.agentsLoading {
                    ProgressView().controlSize(.small)
                    Text("Detectando agentes de IA em \(model.env.name)…")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                }
                if let message = center.message {
                    Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(message.isError ? Neon.amber : Neon.green)
                        .lineLimit(1).truncationMode(.tail).help(message.text)
                }
                Spacer(minLength: 4)
                if center.message != nil && center.acting == nil {
                    Button { center.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                        .help("Dispensar aviso")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.24)))
            .transition(.opacity)
        }
    }

    // MARK: Tab 1 — Limpeza Inteligente

    @ViewBuilder private func cleanupTab(width: CGFloat, height: CGFloat) -> some View {
        let stacked = width < 780
        let leftWidth = min(max(width * 0.38, 280), 420)

        if stacked {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    cleanupHeroCard(compact: true)
                    if !center.topFolders.isEmpty { heavyFoldersCard }
                    if model.env.isLocalMac {
                        AndroidCard(android: center.android, center: center, model: model, theme: theme)
                    }
                    cleanupChecklistCard(scrollable: false)
                }
            }
        } else {
            HStack(alignment: .top, spacing: 14) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        cleanupHeroCard(compact: height < 580)
                        heavyFoldersCard
                        if model.env.isLocalMac {
                            AndroidCard(android: center.android, center: center, model: model, theme: theme)
                        }
                    }
                }
                .frame(width: leftWidth)

                cleanupChecklistCard(scrollable: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func cleanupHeroCard(compact: Bool) -> some View {
        let total = center.totalReclaimableMB
        let selected = center.selectedReclaimableMB
        let fraction: Double = center.scanning ? 0.18 : (total > 0 ? min(1, max(0.03, selected / total)) : 0.02)
        let gaugeSize: CGFloat = compact ? 104 : 124
        let canClean = !center.selectedCategories.isEmpty && !busy && !center.scanning

        return VStack(spacing: compact ? 10 : 14) {
            HStack(alignment: .center) {
                CardTitle(title: "Limpeza inteligente", detail: center.scan == nil ? "" : "\(center.selectedCategories.count) selecionadas")
                Spacer()
                if let freed = center.lastFreedMB, freed > 0 {
                    Label("\(formatMemory(freed)) livres", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Neon.green)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Neon.green.opacity(0.16)))
                }
            }

            ZStack {
                SoftGlow(color: theme.glow, width: gaugeSize * 1.45, height: gaugeSize * 1.2, peak: 0.34)
                RingGauge(fraction: fraction, theme: theme)
                    .frame(width: gaugeSize, height: gaugeSize)
                VStack(spacing: 2) {
                    if center.scanning || center.cleaning {
                        ProgressView().controlSize(.regular)
                    } else {
                        Image(systemName: total > 0 ? "sparkles" : "checkmark.seal.fill")
                            .font(.system(size: compact ? 22 : 26, weight: .semibold))
                            .foregroundStyle(total > 0 ? theme.accent : Neon.green)
                    }
                    if total > 0 && !center.scanning {
                        Text("\(Int((selected / total * 100).rounded()))%")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit().foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            .frame(height: gaugeSize + 4)

            VStack(spacing: 3) {
                Text(center.scanning && center.scan == nil ? "…" : formatMemory(selected))
                    .font(.system(size: compact ? 28 : 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.75)
                Text(heroSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1).minimumScaleFactor(0.85)
            }

            Button {
                let count = center.selectedCategories.count
                let hasReview = center.selectedCategories.contains { !$0.safe }
                let note = hasReview
                    ? "Inclui categoria(s) marcadas para revisar. Confirme antes de prosseguir."
                    : "Somente categorias seguras selecionadas. Dados pessoais não são alterados."
                if confirmAlert("Limpar \(formatMemory(selected)) em \(model.env.name)?",
                                "Remove \(count) categoria(s) selecionada(s). \(note)", button: "Limpar") {
                    Task { await center.runSelectedCleanup(model) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                    Text("Limpar selecionados")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(NeonButtonStyle())
            .disabled(!canClean)

            HStack(spacing: 8) {
                Button {
                    Task { await center.scan(model) }
                } label: {
                    Label("Analisar novamente", systemImage: "arrow.clockwise")
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .disabled(center.scanning || busy)

                Button {
                    center.selectSafe()
                } label: {
                    Label("Selecionar seguros", systemImage: "checkmark.shield")
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .disabled(center.categories.isEmpty || busy)
            }
            .buttonStyle(GlassButtonStyle())
        }
        .pane(16)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var heroSubtitle: String {
        if center.scanning && center.scan == nil { return "Escaneando sistema…" }
        if center.scanFailed && center.scan == nil { return "Não foi possível analisar" }
        guard center.scan != nil else { return "Pronto para analisar" }
        if center.totalReclaimableMB <= 0 { return "Sistema limpo · 0 MB recuperáveis" }
        return "de \(formatMemory(center.totalReclaimableMB)) recuperáveis"
    }

    private var heavyFoldersCard: some View {
        let folders = Array(center.topFolders.prefix(6))
        let maxMB = max(1, folders.map(\.sizeMB).max() ?? 1)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(title: "Maiores pastas", detail: folders.isEmpty ? "" : "abrir em Arquivos")
                Spacer()
                Image(systemName: "folder.fill").font(.system(size: 11)).foregroundStyle(theme.accent.opacity(0.8))
            }

            if folders.isEmpty {
                Text(center.scanning ? "Calculando uso de disco…" : "Nenhuma pasta pesada listada.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 8) {
                    ForEach(folders) { folder in
                        HeavyFolderRow(folder: folder, fraction: folder.sizeMB / maxMB, theme: theme) {
                            openFolder(folder.path)
                        }
                    }
                }
            }
        }
        .pane(14)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func cleanupChecklistCard(scrollable: Bool) -> some View {
        let allSelected = !center.categories.isEmpty && center.selectedIDs.count == center.categories.count

        let listBody = LazyVStack(alignment: .leading, spacing: 8) {
            if center.scanning && center.categories.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("Procurando caches, logs antigos e resíduos…")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else if center.scanFailed && center.categories.isEmpty {
                VStack(spacing: 10) {
                    Label(model.env.isLocalMac ? "O script local não respondeu à análise." : "Sem SSH: o host precisa estar online para analisar.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13)).foregroundStyle(Neon.amber)
                    Button("Tentar novamente") { Task { await center.scan(model) } }
                        .buttonStyle(GlassButtonStyle())
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else if center.categories.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 28)).foregroundStyle(Neon.green)
                    Text("Tudo limpo por aqui.").font(.system(size: 14, weight: .semibold))
                    Text("Nenhuma categoria de limpeza foi encontrada neste host.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ForEach(center.categories) { category in
                    CleanupCategoryCard(
                        category: category,
                        selected: center.selectedIDs.contains(category.id),
                        theme: theme,
                        disabled: busy
                    ) {
                        center.toggleCategory(category.id)
                    }
                }
            }
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CardTitle(title: "Categorias",
                          detail: center.categories.isEmpty ? "" : "\(center.selectedCategories.count) de \(center.categories.count)")
                Spacer()
                if !center.categories.isEmpty {
                    Button(allSelected ? "Desmarcar tudo" : "Selecionar tudo") {
                        if allSelected { center.clearSelection() } else { center.selectAllCategories() }
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(busy)
                }
            }

            if scrollable {
                ScrollView { listBody.padding(.trailing, 2) }
            } else {
                listBody
            }
        }
        .pane(14)
    }

    // MARK: Tab 2 — Pacotes

    private func packagesTab(width: CGFloat) -> some View {
        let manager = center.activeManager
        let rows = center.visiblePackages
        let cleanupAction = manager?.id == "mise" ? "prune" : "cleanup"
        let cleanupLabel = manager?.id == "mise" ? "Prune" : "Limpar cache"
        let compactToolbar = width < 920

        return VStack(alignment: .leading, spacing: 10) {
            managerStrip
            packageToolbar(manager: manager, cleanupAction: cleanupAction, cleanupLabel: cleanupLabel, compact: compactToolbar)

            VStack(alignment: .leading, spacing: 8) {
                if let manager {
                    HStack(spacing: 8) {
                        CardTitle(title: manager.name,
                                  detail: (manager.version.map { "v\($0) · " } ?? "")
                                    + "\(rows.count) exibido(s) de \(manager.installedCount)")
                        Spacer()
                        if manager.outdatedCount > 0 {
                            Label("\(manager.outdatedCount) desatualizado(s)", systemImage: "arrow.up.circle.fill")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Neon.amber)
                        } else {
                            Label("Tudo em dia", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Neon.green)
                        }
                    }
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if center.loadingPackages && center.packages == nil {
                            VStack(spacing: 10) {
                                ProgressView().controlSize(.regular)
                                Text("Listando pacotes instalados e verificando atualizações…")
                                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.68))
                            }
                            .frame(maxWidth: .infinity, minHeight: 160)
                        } else if center.packagesFailed && center.packages == nil {
                            VStack(spacing: 10) {
                                Label(model.env.isLocalMac ? "Não foi possível ler os pacotes locais." : "Sem SSH: não foi possível consultar os pacotes do host.",
                                      systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 13)).foregroundStyle(Neon.amber)
                                Button("Tentar novamente") { Task { await center.loadPackages(model) } }
                                    .buttonStyle(GlassButtonStyle())
                            }
                            .frame(maxWidth: .infinity, minHeight: 160)
                        } else if center.managers.isEmpty {
                            Text("Nenhum gerenciador de pacotes suportado detectado neste host.")
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).padding(14)
                        } else if rows.isEmpty {
                            Text(center.packageFilter == .outdated && center.search.isEmpty
                                 ? "Nenhum pacote desatualizado em \(manager?.name ?? "este gerenciador")."
                                 : "Nenhum pacote encontrado com esse filtro.")
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).padding(14)
                        } else {
                            ForEach(rows) { item in
                                PackageItemRow(
                                    item: item,
                                    theme: theme,
                                    isActing: center.actingPackageID == item.id,
                                    disabled: busy
                                ) {
                                    Task {
                                        await center.runPackageAction(
                                            manager: item.manager, action: "upgrade", name: item.name,
                                            label: "Atualizar \(item.name)", itemID: item.id, model)
                                    }
                                } onUninstall: {
                                    if confirmAlert("Desinstalar \(item.name)?",
                                                    "Remove o pacote \(item.name) (\(item.version)) usando \(manager?.name ?? item.manager) em \(model.env.name).",
                                                    button: "Desinstalar") {
                                        Task {
                                            await center.runPackageAction(
                                                manager: item.manager, action: "uninstall", name: item.name,
                                                label: "Desinstalar \(item.name)", itemID: item.id, model)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .pane(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let output = center.liveOutput {
                outputBanner(output)
            }
        }
    }

    private var managerStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(center.managers) { mgr in
                        let selected = mgr.id == center.activeManager?.id
                        Button {
                            center.selectedManagerID = mgr.id
                            center.search = ""
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: maintenanceSymbol(mgr.icon, fallback: "shippingbox.fill"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(selected ? theme.accent : Color.white.opacity(0.8))
                                Text(mgr.name)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                Text("\(mgr.installedCount)")
                                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(.white.opacity(0.65))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.white.opacity(0.1)))
                                if mgr.outdatedCount > 0 {
                                    Text("\(mgr.outdatedCount)")
                                        .font(.system(size: 10.5, weight: .bold)).monospacedDigit()
                                        .foregroundStyle(Neon.navy)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Neon.amber))
                                        .help("\(mgr.outdatedCount) pacote(s) desatualizado(s)")
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Capsule().fill(selected ? theme.accent.opacity(0.18) : Color.black.opacity(0.24)))
                            .overlay(Capsule().strokeBorder(selected ? theme.accent.opacity(0.75) : Color.white.opacity(0.12), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help(mgr.version.map { "\(mgr.name) \($0)" } ?? mgr.name)
                    }
                    if center.managers.isEmpty && !center.loadingPackages {
                        Text("Nenhum gerenciador carregado").font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                            .padding(.horizontal, 8)
                    }
                }
            }
            Spacer(minLength: 4)
            Button { Task { await center.loadPackages(model) } } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(GlassButtonStyle())
            .disabled(center.loadingPackages || busy)
            .help("Recarregar pacotes")
        }
    }

    @ViewBuilder private func packageToolbar(manager: PackageManagerInfo?, cleanupAction: String,
                                             cleanupLabel: String, compact: Bool) -> some View {
        let searchBox = HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
            TextField("Buscar pacote…", text: $center.search).textFieldStyle(.plain).font(.system(size: 12.5))
            if !center.search.isEmpty {
                Button { center.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.25)))
        .frame(minWidth: 130, idealWidth: 185, maxWidth: 220)

        let filterPicker = Picker("Filtro", selection: $center.packageFilter) {
            ForEach(MaintenanceCenter.PackageFilter.allCases) { f in
                Text(f == .outdated && (manager?.outdatedCount ?? 0) > 0
                     ? "\(f.title) (\(manager?.outdatedCount ?? 0))" : f.title).tag(f)
            }
        }
        .pickerStyle(.segmented).labelsHidden().frame(width: 200)

        let installControls = Group {
            if let manager, manager.canInstall != false {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus.circle").foregroundStyle(theme.accent.opacity(0.85)).font(.system(size: 12))
                        TextField("Instalar pacote…", text: $center.installName)
                            .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced))
                            .autocorrectionDisabled()
                            .onSubmit { triggerInstall(manager: manager) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.25)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
                    .frame(minWidth: 130, idealWidth: 165, maxWidth: 210)

                    Button("Instalar") { triggerInstall(manager: manager) }
                        .buttonStyle(GlassButtonStyle())
                        .disabled(!validPackageName(center.installName) || busy)
                }
            }
        }

        let bulkActions = HStack(spacing: 8) {
            if let manager {
                Button {
                    if confirmAlert("Atualizar todos em \(manager.name)?",
                                    "Atualiza \(manager.outdatedCount) pacote(s) desatualizado(s) em \(model.env.name).",
                                    button: "Atualizar todos") {
                        Task {
                            await center.runPackageAction(
                                manager: manager.id, action: "upgrade-all",
                                label: "Atualizar todos (\(manager.name))", model)
                        }
                    }
                } label: {
                    Label("Atualizar todos", systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(manager.outdatedCount == 0 || busy)

                if manager.canCleanup != false {
                    Button {
                        Task {
                            await center.runPackageAction(
                                manager: manager.id, action: cleanupAction,
                                label: "\(cleanupLabel) (\(manager.name))", model)
                        }
                    } label: {
                        Label(cleanupLabel, systemImage: "sparkles")
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(busy)
                }
            }
        }

        if compact {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    searchBox
                    filterPicker
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    installControls
                    Spacer(minLength: 4)
                    bulkActions
                }
            }
        } else {
            HStack(spacing: 8) {
                searchBox
                filterPicker
                installControls
                Spacer(minLength: 4)
                bulkActions
            }
        }
    }

    private func triggerInstall(manager: PackageManagerInfo) {
        let trimmed = center.installName.trimmingCharacters(in: .whitespaces)
        guard validPackageName(trimmed), !busy else { return }
        Task {
            await center.runPackageAction(
                manager: manager.id, action: "install", name: trimmed,
                label: "Instalar \(trimmed)", model)
        }
    }

    // MARK: Tab 3 — Manutenção

    private func tasksTab(width: CGFloat) -> some View {
        let columns = width < 680
            ? [GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

        return VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                if center.scanning && center.tasks.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("Carregando tarefas de manutenção disponíveis…")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.68))
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if center.tasks.isEmpty {
                    VStack(spacing: 10) {
                        Label("Nenhuma tarefa de manutenção reportada por \(model.env.name).", systemImage: "wrench.and.screwdriver")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                        Button("Analisar novamente") { Task { await center.scan(model) } }
                            .buttonStyle(GlassButtonStyle())
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(center.tasks) { task in
                            MaintenanceTaskCard(
                                task: task,
                                theme: theme,
                                isRunning: center.runningTaskID == task.id,
                                disabled: busy
                            ) {
                                Task { await center.runMaintenanceTask(task, model) }
                            }
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let output = center.liveOutput {
                outputBanner(output)
            }
        }
    }

    // MARK: Tab 4 — Agentes IA

    private func agentsTab(width: CGFloat) -> some View {
        let stacked = width < 760
        let leftWidth = min(max(width * 0.44, 310), 480)

        return VStack(alignment: .leading, spacing: 10) {
            if stacked {
                VStack(alignment: .leading, spacing: 12) {
                    agentsListPane
                        .frame(maxWidth: .infinity, minHeight: 220, maxHeight: 300)
                    agentConsolePane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    agentsListPane
                        .frame(width: leftWidth)
                        .frame(maxHeight: .infinity)
                    agentConsolePane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            if let output = center.liveOutput {
                outputBanner(output)
            }
        }
    }

    private var agentsListPane: some View {
        let rows = center.visibleAgents
        let installedCount = center.installedAgents.count
        let totalCount = center.agents.count
        let updatableCount = center.updatableAgents.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CardTitle(title: "Agentes IA",
                          detail: totalCount == 0 ? "" : "\(installedCount) de \(totalCount) instalados")
                Spacer(minLength: 4)
                Button { Task { await center.loadAgents(model) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(center.agentsLoading || busy)
                .help("Recarregar agentes de IA")
            }

            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    agentFilterButton(title: "Todos", count: totalCount, active: !center.agentFilterInstalled) {
                        center.agentFilterInstalled = false
                    }
                    agentFilterButton(title: "Instalados", count: installedCount, active: center.agentFilterInstalled) {
                        center.agentFilterInstalled = true
                    }
                }
                .padding(3)
                .background(Capsule().fill(Color.black.opacity(0.26)))

                Spacer(minLength: 4)

                Button {
                    if confirmAlert("Atualizar \(updatableCount) agente(s) em \(model.env.name)?",
                                    "Executa a atualização de todos os agentes instalados com suporte a atualização automática.",
                                    button: "Atualizar todos") {
                        Task { await center.updateAllAgents(model) }
                    }
                } label: {
                    Label("Atualizar todos", systemImage: "arrow.up.circle.fill")
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(updatableCount == 0 || busy)
                .help(updatableCount > 0 ? "Atualizar \(updatableCount) agente(s) instalado(s)" : "Nenhum agente atualizável")
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if center.agentsLoading && center.agents.isEmpty {
                        VStack(spacing: 10) {
                            ProgressView().controlSize(.regular)
                            Text("Detectando CLIs, serviços e apps de IA…")
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                        }
                        .frame(maxWidth: .infinity, minHeight: 180)
                    } else if center.agentsFailed && center.agents.isEmpty {
                        VStack(spacing: 10) {
                            Label(model.env.isLocalMac ? "Não foi possível detectar os agentes locais." : "Sem SSH: não foi possível consultar os agentes do host.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 13)).foregroundStyle(Neon.amber)
                                .multilineTextAlignment(.center)
                            Button("Tentar novamente") { Task { await center.loadAgents(model) } }
                                .buttonStyle(GlassButtonStyle())
                        }
                        .frame(maxWidth: .infinity, minHeight: 180)
                    } else if rows.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "brain.head.profile")
                                .font(.system(size: 26)).foregroundStyle(.white.opacity(0.45))
                            Text(center.agentFilterInstalled
                                 ? "Nenhum agente de IA instalado ainda neste host."
                                 : "Nenhum agente de IA retornado pelo host.")
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                            if center.agentFilterInstalled && !center.agents.isEmpty {
                                Button("Ver todos os disponíveis") { center.agentFilterInstalled = false }
                                    .buttonStyle(GlassButtonStyle())
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        ForEach(rows) { agent in
                            AIAgentCard(
                                agent: agent,
                                selected: center.selectedAgent?.id == agent.id,
                                theme: theme,
                                isActing: center.actingAgentID == agent.id,
                                disabled: busy,
                                onSelect: { center.selectedAgentID = agent.id },
                                onInstall: {
                                    Task { await center.installAgent(agent, model) }
                                },
                                onUpdate: {
                                    Task { await center.updateAgent(agent, model) }
                                },
                                onLaunch: {
                                    Task { await center.launchAgent(agent, model) }
                                }
                            )
                        }
                    }
                }
                .padding(.trailing, 2)
            }
        }
        .pane(14)
    }

    private func agentFilterButton(title: String, count: Int, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11.5, weight: active ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(active ? theme.accent : Color.white.opacity(0.55))
            }
            .foregroundStyle(active ? theme.accent : Color.white.opacity(0.75))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(active ? 0.18 : 0.0001)))
        }
        .buttonStyle(.plain)
    }

    private var agentConsolePane: some View {
        let agent = center.selectedAgent
        let accent = agentAccentColor(agent?.accent, fallback: theme.accent)

        return VStack(alignment: .leading, spacing: 10) {
            if let agent {
                // Header
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            IconTile(
                                icon: maintenanceSymbol(agent.icon ?? agentDefaultIcon(agent.kind), fallback: agentDefaultIcon(agent.kind)),
                                theme: Theme(top: 0x2B2552, bottom: 0x131129, glow: 0x5B4BD6, accent: 0x6EF3FF),
                                size: 34
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(accent.opacity(agent.installed ? 0.22 : 0.06))
                                    .allowsHitTesting(false)
                            )
                            if agent.running == true {
                                Circle()
                                    .fill(Neon.green)
                                    .frame(width: 9, height: 9)
                                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
                                    .offset(x: 2, y: 2)
                            }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(agent.name)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                if agent.installed {
                                    if let ver = agent.version, !ver.isEmpty {
                                        Text(ver)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(accent)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Capsule().fill(accent.opacity(0.16)))
                                            .lineLimit(1)
                                    }
                                } else {
                                    Text("não instalado")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Neon.amber)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Capsule().fill(Neon.amber.opacity(0.16)))
                                }
                                Text(agentKindLabel(agent.kind))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.white.opacity(0.10)))
                            }
                            if let path = agent.path, !path.isEmpty {
                                Text(path)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(path)
                            } else if let hint = agent.installHint, !hint.isEmpty, !agent.installed {
                                Text(hint)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(hint)
                            }
                        }

                        Spacer(minLength: 8)

                        if agent.installed && agent.canLaunch == true {
                            Button {
                                Task { await center.launchAgent(agent, model) }
                            } label: {
                                Label("Abrir", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(GlassButtonStyle())
                            .disabled(busy)
                            .help("Abrir \(agent.name) em \(model.env.name)")
                        }

                        if !center.chatLog.isEmpty {
                            Button {
                                center.chatLog.removeAll()
                            } label: {
                                Label("Limpar", systemImage: "trash")
                            }
                            .buttonStyle(GlassButtonStyle())
                            .disabled(center.promptRunning)
                            .help("Limpar histórico do console")
                        }
                    }

                    // Editable cwd bar
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(accent.opacity(0.85))
                        Text("Diretório (cwd)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                        TextField("Ex: /Users/demo/Developer", text: $center.promptCwd)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
                }

                Divider().overlay(Color.white.opacity(0.10))

                if !agent.installed {
                    // Uninstalled agent CTA empty state
                    VStack(spacing: 14) {
                        Spacer(minLength: 10)
                        ZStack {
                            SoftGlow(color: accent, width: 120, height: 90, peak: 0.32)
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(accent.opacity(0.45), lineWidth: 1))
                                .frame(width: 58, height: 58)
                            Image(systemName: maintenanceSymbol(agent.icon ?? agentDefaultIcon(agent.kind), fallback: agentDefaultIcon(agent.kind)))
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(accent)
                        }

                        VStack(spacing: 4) {
                            Text("\(agent.name) não está instalado")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                            Text("Instale em \(model.env.name) para usar o console direto e manter atualizado por aqui.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 380)
                        }

                        if let hint = agent.installHint, !hint.isEmpty {
                            HStack(spacing: 6) {
                                Text(hint)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                                Button {
                                    copyToPasteboard(hint)
                                    model.notice = Model.Notice(text: "Comando copiado.", isError: false)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white.opacity(0.65))
                                }
                                .buttonStyle(.plain)
                                .help("Copiar comando")
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.32)))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
                        }

                        if agent.canInstall == true {
                            Button {
                                Task { await center.installAgent(agent, model) }
                            } label: {
                                HStack(spacing: 8) {
                                    if center.actingAgentID == agent.id {
                                        ProgressView().controlSize(.small)
                                        Text("Instalando \(agent.name)…")
                                    } else {
                                        Image(systemName: "arrow.down.circle.fill")
                                        Text("Instalar \(agent.name)")
                                    }
                                }
                            }
                            .buttonStyle(NeonButtonStyle())
                            .disabled(busy)
                            .help(agent.installHint ?? "Instalar \(agent.name)")
                        } else {
                            Label("Instalação automática indisponível para este agente neste host.", systemImage: "info.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer(minLength: 10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Scrollable chat/response history
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                if center.chatLog.isEmpty && !center.promptRunning {
                                    agentConsoleEmptyState(agent: agent, accent: accent)
                                } else {
                                    ForEach(center.chatLog) { entry in
                                        AgentChatCard(entry: entry, accent: theme.accent) {
                                            copyToPasteboard(entry.response)
                                            model.notice = Model.Notice(text: "Resposta copiada.", isError: false)
                                        }
                                        .id(entry.id)
                                    }
                                    if center.promptRunning {
                                        VStack(alignment: .leading, spacing: 8) {
                                            if let active = center.activePrompt {
                                                HStack(alignment: .top, spacing: 6) {
                                                    Image(systemName: "person.fill")
                                                        .font(.system(size: 10.5))
                                                        .foregroundStyle(accent)
                                                        .padding(.top, 2)
                                                    Text(active)
                                                        .font(.system(size: 12.5, weight: .medium))
                                                        .foregroundStyle(.white.opacity(0.92))
                                                }
                                            }
                                            HStack(spacing: 8) {
                                                ProgressView().controlSize(.small)
                                                Text("Executando em \(agent.name)… (timeout 120s)")
                                                    .font(.system(size: 12, design: .monospaced))
                                                    .foregroundStyle(accent)
                                            }
                                        }
                                        .padding(12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.28)))
                                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(accent.opacity(0.35)))
                                        .id("pending-prompt")
                                    }
                                }
                            }
                            .padding(.trailing, 2)
                        }
                        .onChange(of: center.chatLog.count) {
                            if let lastID = center.chatLog.last?.id {
                                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(lastID, anchor: .bottom) }
                            }
                        }
                        .onChange(of: center.promptRunning) {
                            if center.promptRunning {
                                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("pending-prompt", anchor: .bottom) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Bottom prompt composer
                    if agent.canRunPrompt != false {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .bottom, spacing: 8) {
                                TextField("Pergunte ou dê uma tarefa para \(agent.name)…", text: $center.promptInput, axis: .vertical)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 13))
                                    .lineLimit(1...4)
                                    .disabled(center.promptRunning)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.32)))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.16)))

                                Button {
                                    Task { await center.sendPrompt(model) }
                                } label: {
                                    HStack(spacing: 6) {
                                        if center.promptRunning {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "paperplane.fill")
                                            Text("Enviar")
                                        }
                                    }
                                    .frame(minWidth: 74)
                                }
                                .buttonStyle(NeonButtonStyle())
                                .keyboardShortcut(.return, modifiers: .command)
                                .disabled(center.promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                                .help("Enviar prompt (⌘↩ · timeout 120s)")
                            }
                            HStack(spacing: 6) {
                                Text("⌘↩ para enviar · timeout 120s")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.45))
                                Spacer()
                                if let mgr = agent.manager, !mgr.isEmpty {
                                    Text("via \(mgr)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.45))
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.white.opacity(0.55))
                            Text("\(agent.name) não expõe execução direta de prompt via CLI.")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                            if agent.canLaunch == true {
                                Button {
                                    Task { await center.launchAgent(agent, model) }
                                } label: {
                                    Label("Abrir \(agent.name)", systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(GlassButtonStyle())
                                .disabled(busy)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.24)))
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 32)).foregroundStyle(theme.accent.opacity(0.7))
                    Text("Console Direto do Agente")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Selecione um agente de IA à esquerda para instalar, atualizar, abrir ou enviar prompts diretamente.")
                        .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .pane(14)
    }

    private func agentConsoleEmptyState(agent: AIAgentInfo, accent: Color) -> some View {
        let starters = [
            "Faça um resumo rápido deste diretório",
            "Mostre o git status e últimos commits",
            "Verifique saúde e recursos deste host"
        ]
        return VStack(spacing: 12) {
            Spacer(minLength: 18)
            Image(systemName: agent.canRunPrompt == false ? "macwindow" : "terminal.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(accent.opacity(0.85))
            Text(agent.canRunPrompt == false
                 ? "\(agent.name) pronto para abrir"
                 : "Console direto com \(agent.name)")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text(agent.canRunPrompt == false
                 ? "Este agente opera como aplicativo ou serviço interativo em \(model.env.name)."
                 : "Envie um prompt direto para \(agent.name) rodando em \(model.env.name).")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            if agent.canRunPrompt != false {
                VStack(spacing: 6) {
                    ForEach(starters, id: \.self) { suggestion in
                        Button {
                            center.promptInput = suggestion
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkle")
                                    .font(.system(size: 10))
                                    .foregroundStyle(accent)
                                Text(suggestion)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            } else if agent.canLaunch == true {
                Button {
                    Task { await center.launchAgent(agent, model) }
                } label: {
                    Label("Abrir \(agent.name)", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(NeonButtonStyle())
                .disabled(busy)
            }
            Spacer(minLength: 18)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
    }

    private func outputBanner(_ output: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("Saída recente", systemImage: "terminal.fill")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.accent)
                Spacer()
                Button {
                    copyToPasteboard(output)
                    model.notice = Model.Notice(text: "Saída copiada.", isError: false)
                } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                .help("Copiar saída")

                Button { center.liveOutput = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                    .help("Fechar saída")
            }
            ScrollView {
                Text(output)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 110)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.38)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14)))
    }
}

// MARK: - Subviews

private struct CleanupCategoryCard: View {
    var category: CleanupCategory
    var selected: Bool
    var theme: Theme
    var disabled: Bool
    var onToggle: () -> Void
    @State private var hovering = false

    private var warnTheme: Theme {
        Theme(top: 0x7A4B0A, bottom: 0x3A2104, glow: 0xE68A1E, accent: 0xFFDD86)
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(selected ? theme.accent : Color.white.opacity(0.35))

                IconTile(icon: maintenanceSymbol(category.icon, fallback: "trash.fill"),
                         theme: category.safe ? theme : warnTheme, size: 34)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(category.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(category.safe ? "Seguro" : "Revisar")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(category.safe ? Neon.green : Neon.amber)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((category.safe ? Neon.green : Neon.amber).opacity(0.16)))
                        if let count = category.itemCount, count > 0 {
                            Text("\(count) itens")
                                .font(.system(size: 10, weight: .medium)).monospacedDigit()
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    Text(category.path ?? category.subtitle)
                        .font(.system(size: 11.5, design: category.path != nil ? .monospaced : .default))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1).truncationMode(.middle)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(formatCleanupSize(category.sizeMB))
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(category.sizeMB > 0 ? Color.white : Color.white.opacity(0.45))
                    if category.detail != nil {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected ? theme.accent.opacity(hovering ? 0.16 : 0.11) : Color.white.opacity(hovering ? 0.08 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? theme.accent.opacity(0.45) : Color.white.opacity(0.10), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help([category.subtitle, category.detail, category.path].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

private struct HeavyFolderRow: View {
    var folder: HeavyFolder
    var fraction: Double
    var theme: Theme
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11)).foregroundStyle(theme.accent)
                    Text(folder.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(formatCleanupSize(folder.sizeMB))
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.8))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(hovering ? 0.9 : 0.4))
                }
                MeterBar(fraction: fraction, color: hovering ? Neon.cyan : theme.accent)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(hovering ? 0.09 : 0.02)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Abrir \(folder.path) em Arquivos")
    }
}

private struct PackageItemRow: View {
    var item: PackageItem
    var theme: Theme
    var isActing: Bool
    var disabled: Bool
    var onUpgrade: () -> Void
    var onUninstall: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(item.outdated ? Neon.amber : Neon.green.opacity(0.75))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let kind = item.kind, !kind.isEmpty {
                        Text(kind)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.accent)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(theme.accent.opacity(0.14)))
                    }
                }
                if let desc = item.description, !desc.isEmpty {
                    Text(desc)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(1).truncationMode(.tail)
                }
            }

            Spacer(minLength: 8)

            if item.outdated {
                HStack(spacing: 4) {
                    Text(item.version).foregroundStyle(.white.opacity(0.65))
                    Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Neon.amber)
                    Text(item.latest ?? "novo").foregroundStyle(Neon.amber).fontWeight(.semibold)
                }
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
            } else {
                Text(item.version)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }

            if isActing {
                ProgressView().controlSize(.small).frame(width: 74)
            } else {
                HStack(spacing: 6) {
                    if item.outdated {
                        Button("Atualizar", action: onUpgrade)
                            .buttonStyle(GlassButtonStyle())
                            .disabled(disabled)
                    }
                    Button(action: onUninstall) {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(hovering ? Neon.red : Color.white.opacity(0.55))
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.white.opacity(hovering ? 0.12 : 0.05)))
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .help("Desinstalar \(item.name)")
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(item.outdated ? Neon.amber.opacity(hovering ? 0.10 : 0.05) : Color.white.opacity(hovering ? 0.07 : 0.02)))
        .onHover { hovering = $0 }
    }
}

private struct MaintenanceTaskCard: View {
    var task: MaintenanceTask
    var theme: Theme
    var isRunning: Bool
    var disabled: Bool
    var onRun: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            IconTile(icon: maintenanceSymbol(task.icon, fallback: "wrench.and.screwdriver.fill"),
                     theme: theme, size: 38)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if task.needsSudo == true {
                        Label("sudo", systemImage: "lock.shield.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Neon.amber)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Neon.amber.opacity(0.15)))
                    }
                }
                Text(task.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Rodando…").font(.system(size: 11.5, weight: .medium)).foregroundStyle(theme.accent)
                }
            } else {
                Button("Executar", action: onRun)
                    .buttonStyle(GlassButtonStyle())
                    .disabled(disabled)
            }
        }
        .pane(14)
        .scaleEffect(hovering && !disabled ? 1.01 : 1)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
    }
}

private struct AIAgentCard: View {
    var agent: AIAgentInfo
    var selected: Bool
    var theme: Theme
    var isActing: Bool
    var disabled: Bool
    var onSelect: () -> Void
    var onInstall: () -> Void
    var onUpdate: () -> Void
    var onLaunch: () -> Void
    @State private var hovering = false

    private var accent: Color {
        agentAccentColor(agent.accent, fallback: theme.accent)
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: agent.installed
                                ? [accent.opacity(0.35), theme.glow.opacity(0.25)]
                                : [Color.white.opacity(0.08), Color.white.opacity(0.03)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(agent.installed ? accent.opacity(0.45) : Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .frame(width: 34, height: 34)
                    .overlay(
                        Image(systemName: maintenanceSymbol(agent.icon ?? agentDefaultIcon(agent.kind), fallback: agentDefaultIcon(agent.kind)))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(agent.installed ? accent : Color.white.opacity(0.45))
                    )
                if agent.running == true {
                    Circle()
                        .fill(Neon.green)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color.black.opacity(0.65), lineWidth: 1.2))
                        .offset(x: 2, y: 2)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(agent.installed ? .white : .white.opacity(0.75))
                        .lineLimit(1)
                    if agent.running == true {
                        HStack(spacing: 3) {
                            Circle().fill(Neon.green).frame(width: 5, height: 5)
                            Text("ativo").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Neon.green)
                        }
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Neon.green.opacity(0.15)))
                    } else if !agent.installed {
                        Text("não instalado")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Neon.amber)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(Neon.amber.opacity(0.15)))
                    }
                }

                HStack(spacing: 5) {
                    if agent.installed, let ver = agent.version, !ver.isEmpty {
                        Text(ver)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    } else if !agent.installed {
                        Text(agentKindLabel(agent.kind))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    if let mgr = agent.manager, !mgr.isEmpty {
                        Text(mgr)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(accent.opacity(0.9))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(accent.opacity(0.14)))
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if isActing {
                ProgressView().controlSize(.small).frame(width: 64)
            } else {
                HStack(spacing: 5) {
                    if !agent.installed && agent.canInstall == true {
                        Button(action: onInstall) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.circle.fill").font(.system(size: 11))
                                Text("Instalar").font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(Neon.navy)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(Neon.beam))
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                        .help(agent.installHint ?? "Instalar \(agent.name)")
                    } else if agent.installed {
                        if agent.canUpdate == true {
                            Button(action: onUpdate) {
                                Image(systemName: "arrow.up.circle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.2)))
                            }
                            .buttonStyle(.plain)
                            .disabled(disabled)
                            .help(agent.updateHint ?? "Atualizar \(agent.name)")
                        }
                        if agent.canLaunch == true {
                            Button("Abrir", action: onLaunch)
                                .buttonStyle(GlassButtonStyle())
                                .disabled(disabled)
                                .help("Abrir \(agent.name)")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected
                      ? accent.opacity(hovering ? 0.18 : 0.13)
                      : Color.white.opacity(hovering ? 0.08 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? accent.opacity(0.6) : Color.white.opacity(0.10), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
    }
}

private struct AgentChatCard: View {
    var entry: AgentChatEntry
    var accent: Color
    var onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(entry.ok ? Neon.green : Neon.red)
                        .frame(width: 7, height: 7)
                    Text(entry.agentName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .background(Capsule().fill(accent.opacity(0.14)))

                Text(entry.prompt)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                HStack(spacing: 6) {
                    if let ms = entry.durationMs {
                        Text(formatDurationMs(ms))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    Text(chatTimeFormatter.string(from: entry.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.45))
                    Button(action: onCopy) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("Copiar resposta")
                }
            }

            Text(entry.response)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(entry.ok ? Color.white.opacity(0.90) : Neon.amber)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.32)))
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(entry.ok ? Color.white.opacity(0.12) : Neon.red.opacity(0.35), lineWidth: 1)
        )
    }
}
