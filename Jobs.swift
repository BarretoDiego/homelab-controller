import AppKit
import SwiftUI

// Long Maintenance actions as agent jobs (homelab-agentd ≥ 2.2): live log, elapsed time, cancel, a clear
// reason on failure, and recent jobs to reopen. Older agents keep the synchronous SSH/local-script path.
// Also the "Android (via adb)" card for phones connected to this Mac. Contract: API-DEEP-ANALYSIS.md.

let jobsMinAgentVersion = "2.2.0"

// MARK: - Contract models

struct JobStartResponse: Codable, Equatable {
    var ok: Bool
    var id: String?
    var error: String?
}

struct JobStatus: Codable, Equatable {
    var ok: Bool?
    var id: String
    var label: String?
    var command: String?
    var status: String
    var startedAt: Int?
    var endedAt: Int?
    var elapsedMs: Int?
    var log: String?
    var offset: Int?
    var exitCode: Int?
    var reason: String?
    var isRunning: Bool { jobIsRunning(status) }
}

struct JobSummary: Codable, Equatable, Identifiable {
    var id: String
    var label: String?
    var command: String?
    var status: String
    var startedAt: Int?
    var endedAt: Int?
    var elapsedMs: Int?
    var reason: String?
}

struct JobListResponse: Codable, Equatable {
    var ok: Bool?
    var jobs: [JobSummary]
}

struct AndroidDevice: Codable, Equatable, Identifiable {
    var serial: String
    var state: String
    var model: String?
    var transport: String?
    var dataTotalBytes: Int?
    var dataFreeBytes: Int?
    var id: String { serial }
    var ready: Bool { state == "device" }
}

struct AndroidDevicesResponse: Codable, Equatable {
    var ok: Bool?
    var devices: [AndroidDevice]
    var unsupported: Bool?
}

struct AndroidTrimResponse: Codable, Equatable {
    var ok: Bool
    var freedBytes: Int?
    var freeBefore: Int?
    var freeAfter: Int?
    var error: String?
}

struct AndroidWifiResponse: Codable, Equatable {
    var ok: Bool
    var address: String?
    var error: String?
}

// MARK: - Pure helpers (covered by selftest)

/// "lost" is the app's own state for a job whose agent stopped answering.
func jobIsRunning(_ status: String) -> Bool { status == "running" || status == "queued" || status == "starting" }

func jobStatusTitle(_ status: String) -> String {
    switch status {
    case "running", "queued", "starting": return "Em andamento"
    case "succeeded": return "Concluída"
    case "failed": return "Falhou"
    case "timeout": return "Tempo esgotado"
    case "cancelled": return "Cancelada"
    case "lost": return "Sem contato"
    default: return status
    }
}

/// The `result` object of a finished job, re-encoded so it decodes as the command's own result type.
func jobResultData(_ statusJSON: Data) -> Data? {
    guard let object = try? JSONSerialization.jsonObject(with: statusJSON) as? [String: Any],
          let result = object["result"], !(result is NSNull),
          JSONSerialization.isValidJSONObject(result) else { return nil }
    return try? JSONSerialization.data(withJSONObject: result)
}

/// Non-empty trailing lines of a log, the newest last.
func lastLogLines(_ log: String, _ count: Int) -> [String] {
    let lines = log.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    return Array(lines.suffix(count))
}

/// What went wrong, for a banner: the agent's reason (or the status), then the last lines of output.
/// Never a bare "tempo esgotado".
func jobFailureSummary(status: String, reason: String?, log: String, elapsedMs: Int?) -> String {
    var head = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if head.isEmpty {
        switch status {
        case "timeout": head = "Tempo esgotado" + (elapsedMs.map { " após \(formatDurationMs($0))" } ?? "")
        case "cancelled": head = "Cancelada"
        case "lost": head = "O agente parou de responder durante a tarefa"
        default: head = "Falhou"
        }
    }
    let tail = lastLogLines(log, 3)
    if tail.isEmpty { return head + (status == "timeout" ? " · nenhuma saída registrada" : "") }
    return head + " · " + tail.joined(separator: " ⏎ ")
}

// MARK: - A job as the console sees it

@MainActor
final class JobRun: ObservableObject, Identifiable {
    let id: String
    let label: String
    let command: String?
    let started: Date
    @Published var status: String
    @Published var log = ""
    @Published var elapsedMs: Int?
    @Published var reason: String?
    @Published var exitCode: Int?
    @Published var reconnecting = false
    @Published var cancelling = false
    var resultData: Data?

    /// Keeps the view responsive on huge outputs; the full log is still copied.
    static let displayLimit = 200_000

    init(id: String, label: String, command: String?, status: String = "running", started: Date = Date()) {
        self.id = id; self.label = label; self.command = command; self.status = status; self.started = started
    }

    var running: Bool { jobIsRunning(status) }
    var succeeded: Bool { status == "succeeded" }
    var displayLog: String {
        log.utf8.count > Self.displayLimit ? "… (início omitido; use Copiar log)\n" + String(log.suffix(Self.displayLimit / 2)) : log
    }
    var failureSummary: String { jobFailureSummary(status: status, reason: reason, log: log, elapsedMs: elapsedMs) }
}

struct LongActionResult<T> {
    var value: T?
    var run: JobRun?
}

// MARK: - Runner

extension MaintenanceCenter {
    /// This environment's agent when it can run jobs; nil means the synchronous path.
    func jobsClient(_ model: Model) async -> (client: DeepAgentClient, state: DeepEnvState)? {
        let env = model.env
        let state = deep.state(for: env.id)
        let client = await state.agentClient(env: env, reportedTailscaleIP: model.status?.metrics?.tailscaleIP,
                                             token: model.readAgentToken(), minVersion: jobsMinAgentVersion)
        guard env.id == model.environmentID else { return nil }
        jobsAvailable = client != nil
        return client.map { ($0, state) }
    }

    func checkJobs(_ model: Model) async {
        guard let jobs = await jobsClient(model) else { recentJobs = []; return }
        await refreshRecentJobs(jobs.client, envID: model.environmentID, model)
    }

    func refreshRecentJobs(_ client: DeepAgentClient, envID: String, _ model: Model) async {
        guard let list: JobListResponse = try? await client.post("api/v1/jobs/list", [:], timeout: 10),
              envID == model.environmentID else { return }
        recentJobs = list.jobs
    }

    /// Starts `command` as a job and follows it until it ends. nil when the job could not be started.
    func runJob<T: Decodable>(_ client: DeepAgentClient, command: String, params: [String: Any], label: String,
                              timeoutSec: Int = 3600, as type: T.Type = T.self) async -> (run: JobRun, result: T?)? {
        let body: [String: Any] = ["command": command, "params": params, "label": label, "timeoutSec": timeoutSec]
        guard let start: JobStartResponse = try? await client.post("api/v1/jobs/start", body, timeout: 20),
              start.ok, let id = start.id else { return nil }
        let run = JobRun(id: id, label: label, command: command)
        job = run
        consoleExpanded = true
        await follow(run, client)
        let result = run.resultData.flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        if let list: JobListResponse = try? await client.post("api/v1/jobs/list", [:], timeout: 10) { recentJobs = list.jobs }
        return (run, result)
    }

    /// Polls a job every second, appending new log text, until it is no longer running.
    func follow(_ run: JobRun, _ client: DeepAgentClient) async {
        var offset = run.log.utf8.count
        var misses = 0
        while true {
            do {
                let (data, code) = try await client.raw("api/v1/jobs/status", body: ["id": run.id, "offset": offset], timeout: 15)
                if code == 404 {
                    run.status = "lost"
                    run.reason = "O agente não conhece mais esta tarefa (foi reiniciado?)"
                    return
                }
                guard code == 200, let status = try? JSONDecoder().decode(JobStatus.self, from: data) else {
                    throw DeepAgentError.http(code, nil)
                }
                misses = 0
                run.reconnecting = false
                if let text = status.log, !text.isEmpty { run.log += text }
                offset = status.offset ?? (offset + (status.log?.utf8.count ?? 0))
                run.elapsedMs = status.elapsedMs ?? run.elapsedMs
                run.reason = status.reason
                run.exitCode = status.exitCode
                if !status.isRunning {
                    run.resultData = jobResultData(data)
                    run.status = status.status
                    run.cancelling = false
                    return
                }
            } catch {
                misses += 1
                run.reconnecting = true
                if misses >= 60 {
                    run.status = "lost"
                    run.reason = "Perdi o contato com o agente por 1 minuto; a tarefa pode continuar no host"
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func cancelJob(_ model: Model) async {
        guard let run = job, run.running, let jobs = await jobsClient(model) else { return }
        run.cancelling = true
        if (try? await jobs.client.post("api/v1/jobs/cancel", ["id": run.id], timeout: 10, as: AgentErrorBody.self)) == nil {
            run.cancelling = false
            message = ("Não foi possível cancelar \(run.label).", true)
        }
    }

    /// Shows a past (or still running) job's log in the console.
    func openJob(_ summary: JobSummary, _ model: Model) async {
        guard let jobs = await jobsClient(model) else { return }
        let run = JobRun(id: summary.id, label: summary.label ?? summary.command ?? summary.id, command: summary.command,
                         status: summary.status,
                         started: summary.startedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date())
        run.elapsedMs = summary.elapsedMs
        run.reason = summary.reason
        job = run
        consoleExpanded = true
        await follow(run, jobs.client)
    }

    /// One long action: a job when the agent can, otherwise the synchronous call; then the password flow
    /// when the result asks for it (`accepted` false). The password rides in job params only over loopback
    /// or the tailnet; elsewhere the privileged retry uses SSH as before.
    func longAction<T: Decodable>(_ model: Model, label: String, command: String, params: [String: Any],
                                  jobParams: [String: Any] = [:], timeout: TimeInterval, sudoFirst: Bool = false,
                                  accepted: @escaping (T) -> Bool) async -> LongActionResult<T> {
        let jobs = await jobsClient(model)
        var lastRun: JobRun?
        var jobUnavailable = jobs == nil
        let merged = params.merging(jobParams) { _, new in new }

        func viaJob(_ p: [String: Any]) async -> T? {
            guard let jobs, !jobUnavailable else { return nil }
            guard let outcome: (run: JobRun, result: T?) = await runJob(jobs.client, command: command, params: p, label: label) else {
                jobUnavailable = true
                return nil
            }
            lastRun = outcome.run
            return outcome.result
        }

        if !sudoFirst {
            var first: T? = await viaJob(merged)
            if first == nil && lastRun == nil { first = await model.host(command, params, timeout: timeout) }
            guard let value = first, !accepted(value) else { return LongActionResult(value: first, run: lastRun) }
        }
        if let jobs, !jobUnavailable, jobs.state.transportIsPrivate {
            let value: T? = await model.privileged(label, parameters: merged,
                                                   noResponse: "\(label): a tarefa terminou sem resultado. Veja o log.",
                                                   accepted: accepted) { p in await viaJob(p) }
            return LongActionResult(value: value, run: lastRun)
        }
        let value: T? = await model.privileged(label, command: command, parameters: params, timeout: timeout, accepted: accepted)
        return LongActionResult(value: value, run: lastRun)
    }
}

// MARK: - Console

struct JobConsoleCard: View {
    @ObservedObject var run: JobRun
    @ObservedObject var center: MaintenanceCenter
    @ObservedObject var model: Model
    var theme: Theme
    var maxHeight: CGFloat
    @State private var copied = false

    private var tint: Color {
        if run.running { return theme.accent }
        return run.succeeded ? Neon.green : (run.status == "cancelled" ? Neon.amber : Neon.red)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if !run.running {
                banner
            }
            if center.consoleExpanded {
                logView
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.32)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(tint.opacity(0.35)))
    }

    private var header: some View {
        HStack(spacing: 8) {
            if run.running {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: run.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(tint)
            }
            Text(run.label).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Text(jobStatusTitle(run.status)).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tint)
                .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(tint.opacity(0.15))).fixedSize()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let ms = run.running ? Int(context.date.timeIntervalSince(run.started) * 1000) : (run.elapsedMs ?? 0)
                Text(formatDurationMs(max(ms, run.elapsedMs ?? 0)))
                    .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.6)).fixedSize()
            }
            if run.reconnecting {
                Label("reconectando", systemImage: "wifi.exclamationmark").font(.system(size: 10.5)).foregroundStyle(Neon.amber)
                    .lineLimit(1).fixedSize()
            }
            Spacer(minLength: 4)
            if run.running {
                Button {
                    Task { await center.cancelJob(model) }
                } label: { Label(run.cancelling ? "Cancelando…" : "Cancelar", systemImage: "stop.fill").lineLimit(1) }
                    .buttonStyle(GlassButtonStyle()).disabled(run.cancelling)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(run.log, forType: .string)
                copied = true
                Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(GlassButtonStyle()).disabled(run.log.isEmpty).help("Copiar log completo")
            Button { center.consoleExpanded.toggle() } label: {
                Image(systemName: center.consoleExpanded ? "chevron.down" : "chevron.up")
            }
            .buttonStyle(GlassButtonStyle()).help(center.consoleExpanded ? "Recolher log" : "Mostrar log")
            if !run.running {
                Button { center.job = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(GlassButtonStyle()).help("Fechar console")
            }
        }
    }

    private var banner: some View {
        let text = run.succeeded
            ? "Concluída em \(formatDurationMs(run.elapsedMs ?? 0))" + (lastLogLines(run.log, 1).first.map { " · \($0)" } ?? "")
            : run.failureSummary
        return Label(text, systemImage: run.succeeded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(3).truncationMode(.tail)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(text)
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(run.log.isEmpty ? (run.running ? "Aguardando saída…" : "(sem saída registrada)") : run.displayLog)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(run.log.isEmpty ? 0.45 : 0.85))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(8)
            }
            .frame(minHeight: 60, maxHeight: max(60, maxHeight))
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.35)))
            .onChange(of: run.log.utf8.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}

struct RecentJobsButton: View {
    @ObservedObject var center: MaintenanceCenter
    @ObservedObject var model: Model
    @State private var open = false

    var body: some View {
        Button {
            open.toggle()
            if open { Task { await center.checkJobs(model) } }
        } label: {
            Label("Tarefas recentes", systemImage: "clock.arrow.circlepath").lineLimit(1)
        }
        .buttonStyle(GlassButtonStyle())
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Tarefas recentes").font(.system(size: 13, weight: .bold))
                if center.recentJobs.isEmpty {
                    Text("Nenhuma tarefa registrada neste agente.").font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(center.recentJobs) { item in
                                Button {
                                    open = false
                                    Task { await center.openJob(item, model) }
                                } label: { RecentJobRow(job: item) }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }
            }
            .padding(12)
            .frame(width: 380)
        }
    }
}

private struct RecentJobRow: View {
    var job: JobSummary
    @State private var hovering = false

    var body: some View {
        let ok = job.status == "succeeded"
        let color: Color = jobIsRunning(job.status) ? .accentColor : (ok ? .green : (job.status == "cancelled" ? .orange : .red))
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: jobIsRunning(job.status) ? "circle.dotted" : (ok ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.label ?? job.command ?? job.id).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text([jobStatusTitle(job.status),
                      job.elapsedMs.map(formatDurationMs),
                      job.startedAt.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                if let reason = job.reason, !ok {
                    Text(reason).font(.system(size: 10.5)).foregroundStyle(color).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Android (via adb), this Mac only

@MainActor
final class AndroidCenter: ObservableObject {
    @Published var devices: [AndroidDevice]?
    @Published var loading = false
    @Published var unavailable: String?
    @Published var busySerial: String?
    /// What the busy device is doing, shown with a spinner (trim-caches takes ~45 s on a Galaxy S24).
    @Published var busyText: String?
    @Published var busySince: Date?
    @Published var notes: [String: (text: String, isError: Bool)] = [:]

    func reset() { devices = nil; loading = false; unavailable = nil; busySerial = nil; notes = [:] }

    private func client(_ center: MaintenanceCenter, _ model: Model) async -> DeepAgentClient? {
        guard let jobs = await center.jobsClient(model) else {
            let state = center.deep.state(for: model.env.id)
            unavailable = state.agentVersion.map { "O agente deste Mac está na versão \($0); atualize para \(jobsMinAgentVersion) ou mais nova." }
                ?? "O agente deste Mac (127.0.0.1:7420) não respondeu."
            return nil
        }
        unavailable = nil
        return jobs.client
    }

    func load(_ center: MaintenanceCenter, _ model: Model) async {
        guard !loading, model.env.isLocalMac else { return }
        loading = true
        defer { loading = false }
        guard let client = await client(center, model) else { return }
        do {
            let r: AndroidDevicesResponse = try await client.post("api/v1/android/devices", [:], timeout: 20)
            devices = r.devices
            if r.unsupported == true { unavailable = "Este agente não oferece adb." }
        } catch let error as DeepAgentError {
            unavailable = error.message
        } catch {
            unavailable = error.localizedDescription
        }
    }

    func trimCaches(_ device: AndroidDevice, _ center: MaintenanceCenter, _ model: Model) async {
        guard busySerial == nil, let client = await client(center, model) else { return }
        busySerial = device.serial
        busyText = "Limpando o cache de todos os apps (costuma levar ~1 min)"
        busySince = Date()
        notes[device.serial] = nil
        defer { busySerial = nil; busyText = nil; busySince = nil }
        do {
            let r: AndroidTrimResponse = try await client.post("api/v1/android/trim-caches", ["serial": device.serial], timeout: 240)
            if r.ok {
                let after = r.freeAfter.map { " · \(formatBytes($0)) livres agora" } ?? ""
                notes[device.serial] = ("\(formatBytes(r.freedBytes ?? 0)) liberados\(after)", false)
            } else {
                notes[device.serial] = (r.error ?? "O aparelho recusou a limpeza.", true)
            }
        } catch let error as DeepAgentError {
            notes[device.serial] = (error.message, true)
        } catch {
            notes[device.serial] = (error.localizedDescription, true)
        }
        await load(center, model)
    }

    func enableWifi(_ device: AndroidDevice, _ center: MaintenanceCenter, _ model: Model) async {
        guard busySerial == nil, let client = await client(center, model) else { return }
        busySerial = device.serial
        busyText = "Ativando adb via Wi-Fi"
        busySince = Date()
        notes[device.serial] = nil
        defer { busySerial = nil; busyText = nil; busySince = nil }
        do {
            let r: AndroidWifiResponse = try await client.post("api/v1/android/enable-wifi", ["serial": device.serial], timeout: 60)
            notes[device.serial] = r.ok
                ? ("Conectado via Wi-Fi em \(r.address ?? "?"). Vale até o aparelho reiniciar.", false)
                : (r.error ?? "Não foi possível ativar o adb via Wi-Fi.", true)
        } catch let error as DeepAgentError {
            notes[device.serial] = (error.message, true)
        } catch {
            notes[device.serial] = (error.localizedDescription, true)
        }
        await load(center, model)
    }
}

struct AndroidCard: View {
    @ObservedObject var android: AndroidCenter
    var center: MaintenanceCenter
    var model: Model
    var theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(title: "Android (via adb)", detail: android.devices.map { "\($0.count) aparelho(s)" } ?? "")
                Spacer()
                if android.loading { ProgressView().controlSize(.small) }
                Button { Task { await android.load(center, model) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(GlassButtonStyle()).disabled(android.loading || android.busySerial != nil)
                    .help("Procurar aparelhos")
            }
            if let unavailable = android.unavailable {
                Label(unavailable, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Neon.amber).fixedSize(horizontal: false, vertical: true)
            } else if let devices = android.devices, devices.isEmpty {
                Text("Nenhum aparelho no adb. Conecte por USB com a depuração USB ativa e aceite o aviso no telefone.")
                    .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
            } else if android.devices == nil && !android.loading {
                Text("Procurando aparelhos…").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.55))
            }
            ForEach(android.devices ?? []) { device in
                AndroidDeviceRow(device: device, note: android.notes[device.serial],
                                 busy: android.busySerial == device.serial,
                                 busyText: android.busySerial == device.serial ? android.busyText : nil,
                                 busySince: android.busySince, disabled: android.busySerial != nil, theme: theme,
                                 onTrim: {
                                     if confirmAlert("Limpar o cache de todos os apps?",
                                                     "Em \(device.model ?? device.serial). Só caches são apagados; dados e contas ficam.",
                                                     button: "Limpar cache") {
                                         Task { await android.trimCaches(device, center, model) }
                                     }
                                 },
                                 onWifi: { Task { await android.enableWifi(device, center, model) } })
            }
        }
        .pane(14)
        .fixedSize(horizontal: false, vertical: true)
        .task { if android.devices == nil { await android.load(center, model) } }
    }
}

private struct AndroidDeviceRow: View {
    var device: AndroidDevice
    var note: (text: String, isError: Bool)?
    var busy: Bool
    var busyText: String?
    var busySince: Date?
    var disabled: Bool
    var theme: Theme
    var onTrim: () -> Void
    var onWifi: () -> Void

    var body: some View {
        let total = device.dataTotalBytes ?? 0, free = device.dataFreeBytes ?? 0
        let used = total > 0 ? Double(total - free) / Double(total) : 0
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "iphone.gen3").font(.system(size: 13)).foregroundStyle(theme.accent)
                Text(device.model ?? device.serial).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(device.transport == "tcp" ? "Wi-Fi" : "USB").font(.system(size: 9.5, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.white.opacity(0.12)))
                if !device.ready {
                    Text(device.state).font(.system(size: 10)).foregroundStyle(Neon.amber)
                }
                Spacer(minLength: 4)
            }
            if total > 0 {
                MeterBar(fraction: used, color: used > 0.9 ? Neon.red : theme.accent)
                Text("/data: \(formatBytes(free)) livres de \(formatBytes(total))")
                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { trimButton(true); wifiButton(true) }
                VStack(alignment: .leading, spacing: 6) { trimButton(true); wifiButton(true) }
            }
            if let busyText {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busyText).font(.system(size: 11)).foregroundStyle(theme.accent).lineLimit(2)
                    if let busySince {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(formatDurationMs(Int(context.date.timeIntervalSince(busySince) * 1000)))
                                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.white.opacity(0.55)).fixedSize()
                        }
                    }
                }
            }
            if let note {
                Label(note.text, systemImage: note.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(note.isError ? Neon.amber : Neon.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    private func trimButton(_ label: Bool) -> some View {
        Button(action: onTrim) { Label("Limpar cache de todos os apps", systemImage: "sparkles").lineLimit(1) }
            .buttonStyle(GlassButtonStyle()).disabled(disabled || !device.ready)
    }

    private func wifiButton(_ label: Bool) -> some View {
        Button(action: onWifi) { Label("Manter conectado via Wi-Fi", systemImage: "wifi").lineLimit(1) }
            .buttonStyle(GlassButtonStyle()).disabled(disabled || !device.ready || device.transport == "tcp")
            .help(device.transport == "tcp" ? "Já conectado via Wi-Fi" : "adb tcpip 5555 e conexão pelo IP do aparelho")
    }
}
