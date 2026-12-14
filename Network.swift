import AppKit
import SwiftUI

// Network section: what the host listens on and how it is reached from outside:
// ports and firewall, LAN devices via RPi (WoL & power), Tailscale (serve, funnel), Cloudflare (tunnels).

@MainActor
final class NetworkCenter: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case ports, devices, tailscale, cloudflare
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ports: return "Portas"
            case .devices: return "Dispositivos LAN"
            case .tailscale: return "Tailscale"
            case .cloudflare: return "Cloudflare"
            }
        }
        var icon: String {
            switch self {
            case .ports: return "door.left.hand.open"
            case .devices: return "rectangle.connected.to.line.below"
            case .tailscale: return "point.3.filled.connected.trianglepath.dotted"
            case .cloudflare: return "cloud.fill"
            }
        }
    }

    @Published var tab: Tab = .ports
    @Published var ports: [PortInfo] = []
    @Published var firewall: FirewallInfo?
    @Published var scope: PortScope = .all
    @Published var showUDP = false
    @Published var search = ""
    @Published var lanDevices: [LanDevice] = []
    @Published var lanSubnet: String?
    @Published var lanBroadcast: String?
    @Published var lanInterface: String?
    @Published var lanScannedAt: String?
    @Published var lanFilter: LanDeviceFilter = .all
    @Published var lanSearch = ""
    @Published var lanError: String?
    @Published var actingDeviceID: String?
    @Published var tailscale: TailscaleInfo?
    @Published var cloudflare: CloudflareInfo?
    @Published var loading = false
    @Published var loaded: Set<Tab> = []
    @Published var message: (text: String, isError: Bool)?

    var visiblePorts: [PortInfo] { filterPorts(ports, scope: scope, search: search, udp: showUDP) }
    var visibleLanDevices: [LanDevice] { filterLanDevices(lanDevices, filter: lanFilter, search: lanSearch) }

    func refresh(_ model: Model, forceScan: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        switch tab {
        case .ports:
            if let list: PortList = await model.host("ports", timeout: 30) { ports = list.ports; firewall = list.firewall }
        case .devices:
            let shouldScan = forceScan || !loaded.contains(.devices)
            await loadLanDevicesInternal(model, scan: shouldScan)
        case .tailscale:
            if let info: TailscaleInfo = await model.host("tailscale", timeout: 25) { tailscale = info }
        case .cloudflare:
            if let info: CloudflareInfo = await model.host("cloudflare", timeout: 40) { cloudflare = info }
        }
        loaded.insert(tab)
#if SNAPSHOT
        // Development renders: open on the requested tab.
        if let wanted = ProcessInfo.processInfo.environment["HOMELAB_SNAP_NET"].flatMap(Tab.init(rawValue:)), tab != wanted {
            tab = wanted; loading = false; await refresh(model)
        }
#endif
    }

    private func loadLanDevicesInternal(_ model: Model, scan: Bool) async {
        if let resp = await model.loadLanDevices(scan: scan) {
            if resp.ok {
                lanDevices = resp.devices
                lanSubnet = resp.subnet ?? lanSubnet
                lanBroadcast = resp.broadcast ?? lanBroadcast
                lanInterface = resp.interface ?? lanInterface
                lanScannedAt = resp.scannedAt ?? lanScannedAt
                lanError = nil
            } else {
                lanError = resp.error ?? "O Raspberry Pi retornou erro ao listar a rede."
            }
        } else {
            lanError = "A ponte Raspberry Pi não respondeu via HTTP :7420 nem SSH."
        }
    }

    func scanLanDevices(_ model: Model) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        message = nil
        await loadLanDevicesInternal(model, scan: true)
        loaded.insert(.devices)
        if lanError == nil {
            let onlineCount = lanDevices.filter(\.online).count
            message = ("Varredura concluída: \(onlineCount) de \(lanDevices.count) online.", false)
        }
    }

    func wakeDevice(_ device: LanDevice, wait: Bool, _ model: Model) async {
        guard actingDeviceID == nil else { return }
        actingDeviceID = device.id
        defer { actingDeviceID = nil }
        message = (wait ? "Enviando WoL para \(device.name) e aguardando resposta…" : "Enviando pacote WoL para \(device.name)…", false)
        guard let res = await model.wakeLanDevice(deviceId: device.id, mac: device.mac, wait: wait, waitTimeout: 35) else {
            message = ("Raspberry Pi não respondeu ao Wake-on-LAN.", true)
            return
        }
        if !res.ok {
            message = ("WoL falhou para \(device.name): \(res.error ?? res.output ?? "erro desconhecido")", true)
            return
        }
        if res.onlineAfterWait == true {
            let secs = res.waitedSec.map { String(format: " em %.1fs", $0) } ?? ""
            message = ("\(device.name) acordou\(secs) (\(res.packetsSent) pacote(s) WoL).", false)
            await loadLanDevicesInternal(model, scan: false)
        } else if wait {
            message = ("\(res.packetsSent) pacote(s) WoL enviados para \(device.name); ainda sem resposta no ping.", false)
        } else {
            message = ("\(res.packetsSent) pacote(s) WoL enviados para \(device.name).", false)
        }
    }

    func pingDevice(_ device: LanDevice, _ model: Model) async {
        guard actingDeviceID == nil else { return }
        actingDeviceID = device.id
        defer { actingDeviceID = nil }
        guard let res = await model.runLanDeviceAction(device: device, action: "ping") else {
            message = ("Ping de \(device.name) falhou: RPi inacessível.", true)
            return
        }
        guard res.ok else {
            message = ("Ping de \(device.name): \(res.error ?? res.output ?? "erro")", true)
            return
        }
        if let idx = lanDevices.firstIndex(where: { $0.id == device.id }) {
            if let online = res.online { lanDevices[idx].online = online }
            lanDevices[idx].pingMs = res.pingMs
            if let ssh = res.sshOpen { lanDevices[idx].sshOpen = ssh }
            if let agent = res.agentOpen { lanDevices[idx].agentOpen = agent }
            if let fv = res.filevaultLocked { lanDevices[idx].filevaultLocked = fv }
            if let ip = res.ip, !ip.isEmpty { lanDevices[idx].ip = ip }
        }
        let portsStr = (res.openPorts ?? []).isEmpty ? "sem portas abertas" : "portas " + (res.openPorts ?? []).map(String.init).joined(separator: ", ")
        if res.online == true {
            let msStr = res.pingMs.map { String(format: " · %.1f ms", $0) } ?? ""
            message = ("\(device.name) online\(msStr) (\(portsStr)).", false)
        } else {
            message = ("\(device.name) offline.", false)
        }
    }

    func powerAction(_ device: LanDevice, action: String, label: String, _ model: Model) async {
        guard actingDeviceID == nil else { return }
        actingDeviceID = device.id
        defer { actingDeviceID = nil }
        guard let res = await model.runLanDeviceAction(device: device, action: action) else {
            message = ("\(label) em \(device.name): RPi inacessível.", true)
            return
        }
        let detail = (res.output ?? res.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if res.ok {
            message = ("\(label) enviado para \(device.name)" + (detail.isEmpty ? "." : ": \(detail)"), false)
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.loadLanDevicesInternal(model, scan: false)
                await model.refresh()
            }
        } else {
            let authHint = res.auth == false ? " (requer senha sudo no host)" : ""
            message = ("\(label) em \(device.name) falhou\(authHint)" + (detail.isEmpty ? "." : ": \(detail)"), true)
        }
    }

    func unlockFileVault(_ device: LanDevice, username: String, password: String, _ model: Model) async -> (ok: Bool, detail: String) {
        actingDeviceID = device.id
        defer { actingDeviceID = nil }
        guard let res = await model.runLanDeviceAction(device: device, action: "unlock-filevault", username: username, password: password) else {
            let msg = "Raspberry Pi inacessível para destravar FileVault."
            message = (msg, true)
            return (false, msg)
        }
        let detail = (res.output ?? res.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if res.ok || res.unlocked == true {
            let msg = detail.isEmpty ? "FileVault destravado em \(device.name). O macOS está iniciando." : detail
            message = (msg, false)
            await loadLanDevicesInternal(model, scan: false)
            return (true, msg)
        }
        let msg = detail.isEmpty ? (res.auth == false ? "Senha do FileVault recusada." : "Não foi possível destravar o FileVault.") : detail
        message = (msg, true)
        return (false, msg)
    }

    func saveDevice(id: String?, name: String, ip: String?, mac: String, role: String, wolCapable: Bool,
                    managedHost: String?, altIps: [String], altMacs: [String], _ model: Model) async -> (ok: Bool, error: String?) {
        guard let res = await model.saveLanDevice(id: id, name: name, ip: ip, mac: mac, role: role,
                                                  wolCapable: wolCapable, managedHost: managedHost,
                                                  altIps: altIps, altMacs: altMacs) else {
            return (false, "Raspberry Pi não respondeu ao salvar o dispositivo.")
        }
        if !res.ok {
            return (false, res.error ?? "Erro ao salvar dispositivo.")
        }
        message = ("Dispositivo \"\(name)\" salvo no catálogo do RPi.", false)
        await loadLanDevicesInternal(model, scan: false)
        return (true, nil)
    }

    func deleteDevice(_ device: LanDevice, _ model: Model) async {
        guard actingDeviceID == nil else { return }
        actingDeviceID = device.id
        defer { actingDeviceID = nil }
        guard let res = await model.deleteLanDevice(id: device.id) else {
            message = ("Raspberry Pi não respondeu ao remover \(device.name).", true)
            return
        }
        if res.ok {
            lanDevices.removeAll { $0.id == device.id }
            message = ("Dispositivo \"\(device.name)\" removido.", false)
        } else {
            message = ("Falha ao remover \(device.name): \(res.error ?? "erro")", true)
        }
    }

    func reset() {
        ports = []; firewall = nil; tailscale = nil; cloudflare = nil
        loaded.remove(.ports); loaded.remove(.tailscale); loaded.remove(.cloudflare)
        message = nil
    }

    /// Runs one host action, reports it, opens the address it answers with (logins), and reloads the tab.
    @discardableResult
    func act(_ label: String, command: String, _ parameters: [String: Any], timeout: TimeInterval = 60, _ model: Model) async -> ActionResult? {
        let result: ActionResult? = await model.privileged(label, command: command, parameters: parameters, timeout: timeout) { $0.auth }
        if let result {
            let detail = result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            message = result.ok ? ("\(label): feito.", false) : ("\(label) falhou" + (detail.isEmpty ? "." : ": " + detail), true)
            if result.ok, let url = result.url.flatMap(URL.init(string:)), command != "cloudflare-action" || parameters["action"] as? String == "login" {
                NSWorkspace.shared.open(url)
            }
        }
        await refresh(model)
        return result
    }
}

/// Segmented control in the app's own style.
struct PillTabs<Item: Identifiable & Equatable>: View {
    var items: [Item]
    @Binding var selection: Item
    var title: (Item) -> String
    var icon: (Item) -> String
    var accent: Color

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let selected = item == selection
                Button { selection = item } label: {
                    Label(title(item), systemImage: icon(item))
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(selected ? 0.2 : 0.0001)))
                        .foregroundStyle(selected ? accent : Color.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.25)))
    }
}

struct NetworkSection: View {
    @ObservedObject var model: Model
    @ObservedObject var center: NetworkCenter
    var theme: Theme
    @State private var servePort = "8443"
    @State private var serveTarget = ""
    @State private var serveFunnel = false
    @State private var quickPort = ""
    @State private var tunnelName = ""
    @State private var routeTunnel = ""
    @State private var routeHost = ""
    @State private var serviceToken = ""
    @State private var editorDraft: LanDeviceDraft?
    @State private var fileVaultTarget: LanDevice?
    private let ticker = Timer.publish(every: 20, on: .main, in: .common).autoconnect()

    private var busy: Bool { model.busyAction != nil }
    private var availableTabs: [NetworkCenter.Tab] {
        model.env.isSpecialDevice ? [.devices] : NetworkCenter.Tab.allCases
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            VStack(alignment: .leading, spacing: 12) {
                if w < 880 {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(kicker: center.tab == .devices ? "Bridge Raspberry Pi" : model.env.name, title: "Rede e acesso externo")
                        PillTabs(items: availableTabs, selection: $center.tab, title: \.title, icon: \.icon, accent: theme.accent)
                    }
                } else {
                    HStack(alignment: .center, spacing: 14) {
                        SectionHeader(kicker: center.tab == .devices ? "Bridge Raspberry Pi" : model.env.name, title: "Rede e acesso externo")
                        Spacer(minLength: 8)
                        PillTabs(items: availableTabs, selection: $center.tab, title: \.title, icon: \.icon, accent: theme.accent)
                    }
                }
                HStack(spacing: 10) {
                    if let message = center.message {
                        Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(message.isError ? Neon.amber : Neon.green)
                            .lineLimit(1).truncationMode(.tail).help(message.text)
                    }
                    if let action = model.busyAction {
                        ProgressView().controlSize(.small)
                        Text(action + "…").font(.system(size: 12)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                    }
                    Spacer()
                    if center.loading { ProgressView().controlSize(.small) }
                    Button { Task { await center.refresh(model, forceScan: center.tab == .devices) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(GlassButtonStyle()).help("Atualizar agora")
                }
                .frame(height: 26)
                Group {
                    switch center.tab {
                    case .ports: portsTab(width: w)
                    case .devices: devicesTab(width: w)
                    case .tailscale: tailscaleTab(width: w)
                    case .cloudflare: cloudflareTab(width: w)
                    }
                }
                .disabled(center.tab != .devices && busy && model.passwordRequest == nil)
            }
        }
        .task(id: center.tab) {
            if model.env.isSpecialDevice && center.tab != .devices {
                center.tab = .devices
                return
            }
            await center.refresh(model)
        }
        .onReceive(ticker) { _ in Task { if !busy && center.actingDeviceID == nil { await center.refresh(model) } } }
        .onChange(of: model.environmentID) { _ in
            center.reset()
            if model.env.isSpecialDevice { center.tab = .devices }
            Task { await center.refresh(model) }
        }
        .sheet(item: $editorDraft) { draft in
            LanDeviceEditorSheet(draft: draft, theme: theme) { id, name, ip, mac, role, wol, managed, altIps, altMacs in
                await center.saveDevice(id: id, name: name, ip: ip, mac: mac, role: role, wolCapable: wol,
                                        managedHost: managed, altIps: altIps, altMacs: altMacs, model)
            }
        }
        .sheet(item: $fileVaultTarget) { device in
            FileVaultUnlockSheet(device: device, theme: theme) { username, password in
                await center.unlockFileVault(device, username: username, password: password, model)
            }
        }
    }

    private func loadingText(_ tab: NetworkCenter.Tab) -> some View {
        let offlineMsg = model.env.isLocalMac ? "O script local não respondeu." : "Sem SSH: o host precisa estar online."
        return Text(center.loaded.contains(tab) ? "Nada encontrado." : (model.sshAlias == nil && model.checkedOnce ? offlineMsg : "Carregando…"))
            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).padding(12)
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .semibold)).kerning(1.1).foregroundStyle(.white.opacity(0.5))
    }

    private func fact(_ title: String, _ value: String, tone: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.white.opacity(0.65)).frame(width: 84, alignment: .leading)
            Text(value).fontWeight(.medium).foregroundStyle(tone ?? Color.white).textSelection(.enabled)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
    }

    private func field(_ prompt: String, _ text: Binding<String>, width: CGFloat? = nil, minWidth: CGFloat = 60, secure: Bool = false) -> some View {
        Group {
            if secure { SecureField(prompt, text: text) } else { TextField(prompt, text: text).autocorrectionDisabled() }
        }
        .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.32)))
        .frame(minWidth: width ?? minWidth, maxWidth: width ?? .infinity)
    }

    // MARK: Ports

    private func portsTab(width: CGFloat) -> some View {
        let sideWidth = min(max(width * 0.31, 230), 360)
        let compactBar = width < 920
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                if compactBar {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                                TextField("Porta, serviço ou container", text: $center.search).textFieldStyle(.plain).font(.system(size: 13))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6).background(Capsule().fill(Color.black.opacity(0.25)))
                            Toggle("UDP", isOn: $center.showUDP).toggleStyle(.switch).controlSize(.small).font(.system(size: 12)).fixedSize()
                        }
                        Picker("Alcance", selection: $center.scope) {
                            ForEach(PortScope.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }
                } else {
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                            TextField("Porta, serviço ou container", text: $center.search).textFieldStyle(.plain).font(.system(size: 13))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6).background(Capsule().fill(Color.black.opacity(0.25)))
                        .frame(minWidth: 150, maxWidth: 240)
                        Picker("Alcance", selection: $center.scope) {
                            ForEach(PortScope.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(minWidth: 200, maxWidth: 280)
                        Toggle("UDP", isOn: $center.showUDP).toggleStyle(.switch).controlSize(.small).font(.system(size: 12)).fixedSize()
                        Spacer(minLength: 0)
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let rows = center.visiblePorts
                        if rows.isEmpty { loadingText(.ports).frame(maxWidth: .infinity, alignment: .leading) }
                        ForEach(rows) { port in portRow(port) }
                    }
                    .padding(.vertical, 4)
                }
                .pane(6)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    if model.env.isLocalMac {
                        caption("Acesso local neste Mac")
                        Text("Todas as portas TCP abrem diretamente em localhost no navegador — sem precisar de túnel SSH.")
                            .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.65)).fixedSize(horizontal: false, vertical: true)
                    } else {
                        caption("Túneis SSH abertos por este app")
                        if model.tunnels.isEmpty {
                            Text("Portas que só escutam no próprio host abrem aqui por um túnel SSH quando você clica em Abrir.")
                                .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(model.tunnels.keys.sorted(), id: \.self) { remote in
                            HStack {
                                Text(verbatim: "localhost:\(model.tunnels[remote] ?? 0) → host:\(remote)").font(.system(size: 12, design: .monospaced))
                                Spacer()
                                Button("Fechar") { model.closeTunnel(remote) }.buttonStyle(GlassButtonStyle())
                            }
                        }
                    }
                }
                .pane(14).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        caption(model.env.isMac ? "Firewall (macOS)" : "Firewall (ufw)")
                        Spacer()
                        let state = center.firewall?.state ?? "unknown"
                        Text(state == "active" ? "ativo" : (state == "inactive" ? "desligado" : "desconhecido"))
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(state == "active" ? Neon.green : Neon.amber)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(center.firewall?.rules ?? [], id: \.self) { rule in
                                Text(rule).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.8))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if center.firewall?.rules.isEmpty != false {
                                Text("Sem regras listadas.").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.55))
                            }
                        }
                    }
                    Text(model.env.isMac ? "Firewall de Aplicativos do macOS (ALF)." : "Portas publicadas pelo Docker passam por fora do ufw.")
                        .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.45))
                }
                .pane(14)
            }
            .frame(width: sideWidth)
        }
    }

    private func portRow(_ port: PortInfo) -> some View {
        let tone: Color = port.exposure == "public" ? Neon.amber : (port.exposure == "tailnet" ? theme.accent : Color.white.opacity(0.55))
        return HStack(spacing: 10) {
            Text(verbatim: "\(port.port)").font(.system(size: 14, weight: .semibold, design: .monospaced)).frame(width: 56, alignment: .leading)
            Text(port.proto == "udp" ? "udp · " + exposureTitle(port.exposure) : exposureTitle(port.exposure))
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tone)
                .padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill(tone.opacity(0.16)))
                .frame(width: 82, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(port.owner).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text((port.container.isEmpty ? port.process : "container · " + port.process) + " · " + port.addresses.joined(separator: ", "))
                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if port.ufwAllowed == true {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(Neon.green).help("Liberada no ufw")
            }
            if model.tunnels[port.port] != nil && port.exposure == "local" {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(theme.accent).help("Túnel SSH aberto")
            }
            if port.proto == "tcp" {
                let needsTunnel = !model.env.isLocalMac && port.exposure == "local" && model.tunnels[port.port] == nil
                Button(needsTunnel ? "Túnel" : "Abrir") { Task { await model.openPort(port) } }
                    .buttonStyle(GlassButtonStyle())
                    .help(model.env.isLocalMac ? "Abre em localhost no navegador" : (port.exposure == "local" ? "Abre um túnel SSH e mostra no navegador" : "Abre no navegador"))
            }
            Menu {
                if let url = portURL(port, environment: model.env, tunnelPort: model.tunnels[port.port]) {
                    Button("Copiar endereço") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    }
                }
                if !model.env.isMac && port.exposure != "local" {
                    if port.ufwAllowed == true {
                        Button("Remover a liberação no ufw") {
                            Task { await center.act("Fechar \(port.port) no ufw", command: "ufw-action", ["port": port.port, "proto": port.proto, "action": "remove"], model) }
                        }
                    } else {
                        Button("Liberar no ufw…") {
                            if confirmAlert("Liberar a porta \(port.port)/\(port.proto) no firewall?",
                                            "Qualquer máquina que alcance este host pela rede poderá conectar nela.", button: "Liberar") {
                                Task { await center.act("Liberar \(port.port) no ufw", command: "ufw-action", ["port": port.port, "proto": port.proto, "action": "allow"], model) }
                            }
                        }
                    }
                }
                if port.proto == "tcp" && center.tailscale?.installed != false {
                    Button("Publicar na tailnet (HTTPS)…") {
                        servePort = "8443"; serveTarget = String(port.port); serveFunnel = false
                        center.tab = .tailscale
                    }
                    Button("Túnel rápido do Cloudflare…") {
                        quickPort = String(port.port)
                        center.tab = .cloudflare
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    // MARK: LAN Devices (via Raspberry Pi)

    private func devicesTab(width: CGFloat) -> some View {
        let onlineCount = center.lanDevices.filter(\.online).count
        let totalCount = center.lanDevices.count
        let compactBar = width < 920
        return VStack(alignment: .leading, spacing: 10) {
            // Top bar: subnet info + scan + add
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu.fill").foregroundStyle(theme.accent)
                    Text(center.lanSubnet ?? "192.168.1.0/24")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    if let iface = center.lanInterface, !iface.isEmpty {
                        Text("· \(iface)").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                    }
                    if totalCount > 0 {
                        Text("· \(onlineCount)/\(totalCount) online")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(onlineCount > 0 ? Neon.green : Color.white.opacity(0.65))
                    }
                }
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.28)))
                Spacer(minLength: 6)
                Button {
                    Task { await center.scanLanDevices(model) }
                } label: {
                    Label(center.loading ? "Escaneando…" : "Escanear rede via RPi", systemImage: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(center.loading || center.actingDeviceID != nil)
                Button {
                    editorDraft = LanDeviceDraft(existing: nil)
                } label: {
                    Label("Adicionar", systemImage: "plus")
                }
                .buttonStyle(GlassButtonStyle())
            }

            // Search & filter bar
            if compactBar {
                VStack(alignment: .leading, spacing: 6) {
                    lanSearchField
                    Picker("Filtro", selection: $center.lanFilter) {
                        ForEach(LanDeviceFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
            } else {
                HStack(spacing: 10) {
                    lanSearchField.frame(minWidth: 180, maxWidth: 290)
                    Picker("Filtro", selection: $center.lanFilter) {
                        ForEach(LanDeviceFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(minWidth: 260, maxWidth: 360)
                    Spacer(minLength: 0)
                    if let scanned = center.lanScannedAt {
                        Text("Varredura: " + formatLanTimestamp(scanned))
                            .font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).monospacedDigit()
                    }
                }
            }

            if let err = center.lanError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Neon.amber)
                    Text(err).font(.system(size: 12)).foregroundStyle(Neon.amber)
                    Spacer()
                    Button("Tentar novamente") { Task { await center.scanLanDevices(model) } }
                        .buttonStyle(GlassButtonStyle())
                }
                .pane(10)
            }

            ScrollView {
                LazyVStack(spacing: 6) {
                    let rows = center.visibleLanDevices
                    if rows.isEmpty {
                        if center.loading && center.lanDevices.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Escaneando a rede local pelo Raspberry Pi…")
                                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        } else {
                            Text(center.lanDevices.isEmpty ? "Nenhum dispositivo encontrado. Clique em \"Escanear rede via RPi\"." : "Nenhum dispositivo corresponde ao filtro.")
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        }
                    }
                    ForEach(rows) { device in
                        lanDeviceRow(device)
                    }
                }
                .padding(.vertical, 4).padding(.horizontal, 2)
            }
            .pane(8)
        }
    }

    private var lanSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
            TextField("Nome, IP, MAC, fabricante ou papel", text: $center.lanSearch)
                .textFieldStyle(.plain).font(.system(size: 13))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.25)))
    }

    private func lanBadge(_ text: String, color: Color, icon: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 9)) }
            Text(text).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.16)))
    }

    private func lanDeviceRow(_ device: LanDevice) -> some View {
        let isActing = center.actingDeviceID == device.id
        let anyActing = center.actingDeviceID != nil
        return HStack(spacing: 10) {
            // Online status + role icon
            ZStack {
                Circle()
                    .fill(device.online ? Neon.green.opacity(0.2) : Color.white.opacity(0.06))
                    .frame(width: 34, height: 34)
                Image(systemName: device.roleIcon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(device.online ? theme.accent : Color.white.opacity(0.45))
                Circle()
                    .fill(device.online ? Neon.green : Color.white.opacity(0.32))
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.2))
                    .offset(x: 11, y: 11)
            }
            .frame(width: 36, height: 36)

            // Main info
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if !device.hostname.isEmpty && device.hostname.lowercased() != device.name.lowercased() {
                        Text(device.hostname).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                    lanBadge(device.roleTitle, color: Color.white.opacity(0.75))
                    if let ms = device.pingMs, device.online {
                        Text(ms < 1 ? "<1 ms" : String(format: "%.1f ms", ms))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Neon.green.opacity(0.9))
                    }
                }
                HStack(spacing: 8) {
                    if let ip = device.ip, !ip.isEmpty {
                        Text(ip + (device.altIps.isEmpty ? "" : " (+\(device.altIps.count))"))
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                            .textSelection(.enabled)
                            .help(([ip] + device.altIps).joined(separator: ", "))
                    } else {
                        Text("sem IP").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                    }
                    if let mac = device.mac, !mac.isEmpty {
                        Text(mac).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.6))
                            .textSelection(.enabled)
                            .help(([mac] + device.altMacs).joined(separator: ", "))
                    }
                    if !device.vendor.isEmpty {
                        Text("· " + device.vendor).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                }
                HStack(spacing: 5) {
                    if let tsIP = device.tailscaleIp, !tsIP.isEmpty {
                        lanBadge("Tailscale · \(tsIP)", color: device.tailscaleOnline ? theme.accent : Color.white.opacity(0.5),
                                 icon: "point.3.filled.connected.trianglepath.dotted")
                    }
                    if device.sshOpen {
                        lanBadge("SSH", color: Neon.green, icon: "terminal")
                    }
                    if device.agentOpen {
                        lanBadge("Agente", color: theme.accent, icon: "bolt.horizontal.fill")
                    }
                    if device.filevaultLocked {
                        lanBadge("FileVault travado", color: Neon.amber, icon: "lock.fill")
                    }
                }
            }
            Spacer(minLength: 8)

            // Action buttons
            HStack(spacing: 6) {
                if isActing {
                    ProgressView().controlSize(.small).padding(.trailing, 4)
                }
                if device.filevaultLocked {
                    Button {
                        fileVaultTarget = device
                    } label: {
                        Label("Destravar FileVault", systemImage: "lock.open.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(GlassButtonStyle())
                    .tint(Neon.amber)
                    .disabled(anyActing)
                }
                if device.canWake {
                    Button {
                        Task { await center.wakeDevice(device, wait: true, model) }
                    } label: {
                        Label("Acordar", systemImage: "bolt.circle.fill")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(anyActing)
                    .help("Enviar Wake-on-LAN pelo Raspberry Pi e aguardar resposta")
                }
                Button {
                    Task { await center.pingDevice(device, model) }
                } label: {
                    Label("Pingar", systemImage: "waveform.path.ecg")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(anyActing || (device.ip?.isEmpty ?? true))
                .help("Testar ping e portas abertas a partir do RPi")

                if device.isManaged {
                    Menu {
                        if device.canSuspend {
                            Button("Suspender…") {
                                if confirmAlert("Suspender \(device.name)?",
                                                "O dispositivo entra em suspensão e poderá ser acordado via Wake-on-LAN pelo Raspberry Pi.",
                                                button: "Suspender") {
                                    Task { await center.powerAction(device, action: "suspend", label: "Suspender", model) }
                                }
                            }
                        }
                        if device.canReboot {
                            Button("Reiniciar…") {
                                if confirmAlert("Reiniciar \(device.name)?",
                                                "Sessões e serviços em andamento em \(device.name) serão interrompidos.",
                                                button: "Reiniciar") {
                                    Task { await center.powerAction(device, action: "reboot", label: "Reiniciar", model) }
                                }
                            }
                        }
                        if device.canPoweroff {
                            Button("Desligar…") {
                                if confirmAlert("Desligar \(device.name)?",
                                                "Desliga \(device.name) agora. Dispositivos com Wake-on-LAN podem ser religados depois pelo RPi.",
                                                button: "Desligar") {
                                    Task { await center.powerAction(device, action: "poweroff", label: "Desligar", model) }
                                }
                            }
                        }
                    } label: {
                        Label("Energia", systemImage: "power").font(.system(size: 11.5))
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(anyActing)
                    .help("Ações de energia para host gerenciado")
                }

                Menu {
                    if let ip = device.ip, !ip.isEmpty {
                        Button("Copiar IP (\(ip))") { copyToPasteboard(ip) }
                    }
                    if let mac = device.mac, !mac.isEmpty {
                        Button("Copiar MAC (\(mac))") { copyToPasteboard(mac) }
                    }
                    if let ts = device.tailscaleIp, !ts.isEmpty {
                        Button("Copiar IP Tailscale (\(ts))") { copyToPasteboard(ts) }
                    }
                    if device.canWake {
                        Divider()
                        Button("Acordar (WoL sem aguardar)") {
                            Task { await center.wakeDevice(device, wait: false, model) }
                        }
                    }
                    if device.canUnlockFileVault {
                        Button("Destravar FileVault…") { fileVaultTarget = device }
                    }
                    Divider()
                    Button("Editar…") { editorDraft = LanDeviceDraft(existing: device) }
                    Button("Remover…") {
                        if confirmAlert("Remover \(device.name) do catálogo?",
                                        "O dispositivo sai da lista salva no Raspberry Pi. Ele pode voltar a aparecer se responder em uma nova varredura.",
                                        button: "Remover") {
                            Task { await center.deleteDevice(device, model) }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 14))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(anyActing)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))
        .accessibilityElement(children: .contain)
    }

    private func formatLanTimestamp(_ raw: String) -> String {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: raw) {
            return date.formatted(date: .omitted, time: .standard)
        }
        return raw
    }

    // MARK: Tailscale

    @ViewBuilder private func tailscaleTab(width: CGFloat) -> some View {
        let leftWidth = min(max(width * 0.44, 310), 480)
        if let ts = center.tailscale {
            if !ts.installed {
                installCard("Tailscale não está instalado neste host",
                            "O Tailscale dá ao host um endereço privado que funciona de qualquer lugar, sem abrir portas no roteador.",
                            button: "Instalar Tailscale") {
                    if confirmAlert("Instalar o Tailscale em \(model.env.name)?", model.env.isMac ? "Instala o Tailscale via Homebrew." : "Roda o instalador oficial (tailscale.com/install.sh) com sudo.", button: "Instalar") {
                        Task { await center.act("Instalar Tailscale", command: "tailscale-action", ["action": "install"], timeout: 440, model) }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 7) {
                                caption("Estado")
                                fact("Ligação", ts.running ? "conectado" : (ts.state ?? "parado"), tone: ts.running ? Neon.green : Neon.amber)
                                fact("Nome", ts.name ?? "—")
                                fact("Endereços", (ts.ips ?? []).joined(separator: "  "))
                                fact("Tailnet", ts.tailnet ?? "—")
                                fact("Versão", ts.version ?? "—")
                                ForEach(ts.health ?? [], id: \.self) { line in
                                    Label(line, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Neon.amber)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack {
                                    if ts.running {
                                        Button("Desconectar…") {
                                            if confirmAlert("Desconectar o host da tailnet?",
                                                            "O acesso pelo endereço do Tailscale cai na hora. Se este Mac chega ao host por ele, o app perde o host até alguém religar lá.",
                                                            button: "Desconectar") {
                                                Task { await center.act("Desconectar Tailscale", command: "tailscale-action", ["action": "down"], model) }
                                            }
                                        }
                                    } else {
                                        Button("Conectar e autenticar") {
                                            Task { await center.act("Conectar Tailscale", command: "tailscale-action", ["action": "up"], model) }
                                        }
                                    }
                                }
                                .buttonStyle(GlassButtonStyle()).padding(.top, 2)
                            }
                            .pane(14).fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 8) {
                                caption("Publicar um serviço local")
                                HStack(spacing: 8) {
                                    Text("https :").font(.system(size: 12)).fixedSize()
                                    field("8443", $servePort, width: 64)
                                    Image(systemName: "arrow.right").foregroundStyle(.white.opacity(0.5))
                                    field("porta ou http://127.0.0.1:3000", $serveTarget, minWidth: 110)
                                }
                                Toggle(isOn: $serveFunnel) {
                                    Text("Funnel: público na internet (só nas portas 443, 8443 e 10000)").font(.system(size: 11.5))
                                }
                                .toggleStyle(.switch).controlSize(.small)
                                HStack {
                                    Button("Publicar") { publishServe() }.buttonStyle(GlassButtonStyle()).disabled(!serveValid)
                                    if !serveTarget.isEmpty && !validServeTarget(serveTarget) {
                                        Text("O destino precisa ser local.").font(.system(size: 11)).foregroundStyle(Neon.amber)
                                    }
                                }
                            }
                            .pane(14).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(width: leftWidth)
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            caption("Publicado pelo Tailscale (\(ts.serve.count))")
                            ScrollView {
                                VStack(spacing: 4) {
                                    ForEach(ts.serve) { entry in serveRow(entry) }
                                    if ts.serve.isEmpty { Text("Nada publicado.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.55)).frame(maxWidth: .infinity, alignment: .leading) }
                                }
                            }
                        }
                        .pane(14)
                        VStack(alignment: .leading, spacing: 6) {
                            caption("Máquinas na tailnet (\(ts.peers.count))")
                            ScrollView {
                                VStack(spacing: 4) {
                                    ForEach(ts.peers) { peer in
                                        HStack(spacing: 8) {
                                            Circle().fill(peer.online ? Neon.green : Color.white.opacity(0.35)).frame(width: 7, height: 7)
                                            Text(peer.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                            Text(peer.os).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                                            Spacer()
                                            Text(peer.ip).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.7)).textSelection(.enabled)
                                        }
                                    }
                                }
                            }
                        }
                        .pane(14).frame(minHeight: 110, maxHeight: 150)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            loadingText(.tailscale).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var serveValid: Bool {
        guard let port = Int(servePort), (1...65535).contains(port), validServeTarget(serveTarget) else { return false }
        return !serveFunnel || funnelPorts.contains(port)
    }

    private func publishServe() {
        guard let port = Int(servePort) else { return }
        if serveFunnel && !confirmAlert("Publicar na internet pelo Funnel?",
                                        "Qualquer pessoa com o endereço chega ao serviço em \(serveTarget), sem login.", button: "Publicar") { return }
        let params: [String: Any] = ["action": "serve-add", "port": port, "target": serveTarget.trimmingCharacters(in: .whitespaces), "funnel": serveFunnel]
        Task {
            if await center.act(serveFunnel ? "Publicar no Funnel" : "Publicar na tailnet", command: "tailscale-action", params, model)?.ok == true {
                serveTarget = ""
            }
        }
    }

    private func serveRow(_ entry: ServeEntry) -> some View {
        HStack(spacing: 8) {
            Text(entry.funnel ? "público" : "tailnet").font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(entry.funnel ? Neon.amber : theme.accent)
                .padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill((entry.funnel ? Neon.amber : theme.accent).opacity(0.16)))
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.url).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Text("→ " + entry.target).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 6)
            if let url = URL(string: entry.url), entry.url.hasPrefix("https") {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }.buttonStyle(.plain).help("Abrir")
            }
            Button {
                if confirmAlert("Parar de publicar \(entry.url)?", "O serviço local continua rodando; só some este endereço.", button: "Parar") {
                    Task { await center.act("Remover publicação", command: "tailscale-action", ["action": "serve-remove", "port": entry.port, "funnel": entry.funnel], model) }
                }
            } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("Parar de publicar")
        }
        .padding(.vertical, 3)
    }

    private func installCard(_ title: String, _ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 18, weight: .semibold, design: .rounded))
            Text(text).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
            Button(button, action: action).buttonStyle(NeonButtonStyle())
        }
        .pane(20).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Cloudflare

    @ViewBuilder private func cloudflareTab(width: CGFloat) -> some View {
        let leftWidth = min(max(width * 0.46, 320), 500)
        if let cf = center.cloudflare {
            if !cf.installed {
                installCard("cloudflared não está instalado neste host",
                            "Os túneis do Cloudflare publicam um serviço local num domínio seu, sem abrir portas no roteador.",
                            button: "Instalar cloudflared") {
                    if confirmAlert("Instalar o cloudflared em \(model.env.name)?", model.env.isMac ? "Instala cloudflared via Homebrew." : "Baixa o pacote oficial do GitHub da Cloudflare e instala com sudo.", button: "Instalar") {
                        Task { await center.act("Instalar cloudflared", command: "cloudflare-action", ["action": "install"], timeout: 400, model) }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 7) {
                                caption("Estado")
                                fact("Versão", cf.version ?? "—")
                                fact("Conta", cf.loggedIn == true ? "autenticada" : "sem login", tone: cf.loggedIn == true ? Neon.green : Neon.amber)
                                fact("Serviço", cf.serviceInstalled == true ? (cf.service == "active" ? "ativo" : (cf.service ?? "parado")) : "não instalado",
                                     tone: cf.service == "active" ? Neon.green : nil)
                                if let config = cf.config { fact("Config", config) }
                                if let error = cf.error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Neon.amber) }
                                FlowLayout(spacing: 8) {
                                    if cf.loggedIn != true {
                                        Button("Entrar na Cloudflare") {
                                            Task { await center.act("Login na Cloudflare", command: "cloudflare-action", ["action": "login"], model) }
                                        }
                                    }
                                    if let config = cf.config {
                                        Button("Editar config") { model.editor = Model.EditorRequest(path: config, title: "Configuração do cloudflared", reload: nil) }
                                    }
                                    if cf.serviceInstalled == true {
                                        Button("Reiniciar serviço") {
                                            let unit = model.env.isMac ? "com.cloudflare.cloudflared" : "cloudflared.service"
                                            Task { await center.act("Reiniciar cloudflared", command: "service-action", ["scope": "system", "unit": unit, "action": "restart"], model) }
                                        }
                                        Button("Remover serviço…") {
                                            if confirmAlert("Remover o serviço do cloudflared?", "Os túneis que ele mantém saem do ar.", button: "Remover") {
                                                Task { await center.act("Remover serviço", command: "cloudflare-action", ["action": "service-uninstall"], model) }
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(GlassButtonStyle()).padding(.top, 2)
                            }
                            .pane(14).fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 8) {
                                caption("Túnel rápido (endereço temporário trycloudflare.com)")
                                HStack(spacing: 8) {
                                    Text("porta local").font(.system(size: 12)).fixedSize()
                                    field("3000", $quickPort, width: 80)
                                    Button("Publicar") {
                                        guard let port = Int(quickPort), (1...65535).contains(port) else { return }
                                        if confirmAlert("Publicar a porta \(port) na internet?",
                                                        "O Cloudflare cria um endereço público temporário. Qualquer pessoa com ele chega ao serviço.", button: "Publicar") {
                                            Task { await center.act("Túnel rápido da porta \(port)", command: "cloudflare-action", ["action": "quick-start", "port": port], timeout: 60, model) }
                                        }
                                    }
                                    .buttonStyle(GlassButtonStyle()).disabled(Int(quickPort).map { !(1...65535).contains($0) } ?? true)
                                }
                                ForEach(cf.quick) { quick in
                                    HStack(spacing: 8) {
                                        Text(verbatim: ":\(quick.port)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        Text(quick.url.isEmpty ? "aguardando endereço…" : quick.url).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                        Spacer(minLength: 4)
                                        if let url = URL(string: quick.url), !quick.url.isEmpty {
                                            Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }.buttonStyle(.plain).help("Abrir")
                                            Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(quick.url, forType: .string) } label: {
                                                Image(systemName: "doc.on.doc")
                                            }
                                            .buttonStyle(.plain).help("Copiar")
                                        }
                                        Button { Task { await center.act("Parar túnel rápido", command: "cloudflare-action", ["action": "quick-stop", "port": quick.port], model) } } label: {
                                            Image(systemName: "xmark.circle.fill")
                                        }
                                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("Parar")
                                    }
                                }
                            }
                            .pane(14).fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 8) {
                                caption("Serviço gerenciado pelo painel da Cloudflare")
                                HStack(spacing: 8) {
                                    field("token do túnel (Zero Trust › Tunnels)", $serviceToken, minWidth: 120, secure: true)
                                    Button("Instalar serviço") {
                                        let token = serviceToken
                                        serviceToken = ""
                                        Task { await center.act("Instalar serviço do cloudflared", command: "cloudflare-action", ["action": "service-install", "token": token], timeout: 100, model) }
                                    }
                                    .buttonStyle(GlassButtonStyle()).fixedSize().disabled(serviceToken.count < 20)
                                }
                                Text(model.env.isMac ? "O cloudflared registra um LaunchDaemon com o token neste Mac." : "O cloudflared grava o token no arquivo da unidade systemd do host.")
                                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.45))
                            }
                            .pane(14).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(width: leftWidth)
                    VStack(alignment: .leading, spacing: 8) {
                        caption("Túneis da conta (\(cf.tunnels.count))")
                        ScrollView {
                            VStack(spacing: 5) {
                                ForEach(cf.tunnels) { tunnel in
                                    HStack(spacing: 8) {
                                        Circle().fill(tunnel.connections > 0 ? Neon.green : Color.white.opacity(0.35)).frame(width: 7, height: 7)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(tunnel.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                            Text(tunnel.connections > 0 ? "\(tunnel.connections) conexões · criado em \(tunnel.created)" : "sem conexões · criado em \(tunnel.created)")
                                                .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55))
                                        }
                                        Spacer()
                                        Button("DNS") { routeTunnel = tunnel.name }.buttonStyle(GlassButtonStyle()).help("Apontar um domínio para este túnel")
                                        Button {
                                            if confirmAlert("Excluir o túnel \(tunnel.name)?", "Os domínios apontados para ele param de responder. Não dá para desfazer.", button: "Excluir") {
                                                Task { await center.act("Excluir túnel \(tunnel.name)", command: "cloudflare-action", ["action": "tunnel-delete", "name": tunnel.name], model) }
                                            }
                                        } label: { Image(systemName: "trash") }
                                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("Excluir túnel")
                                    }
                                }
                                if cf.tunnels.isEmpty {
                                    Text(cf.loggedIn == true ? "Nenhum túnel nesta conta." : "Entre na Cloudflare para listar os túneis.")
                                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.55)).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        if cf.loggedIn == true {
                            Divider().overlay(Color.white.opacity(0.15))
                            HStack(spacing: 8) {
                                field("nome do novo túnel", $tunnelName, minWidth: 100)
                                Button("Criar túnel") {
                                    let name = tunnelName
                                    tunnelName = ""
                                    Task { await center.act("Criar túnel \(name)", command: "cloudflare-action", ["action": "tunnel-create", "name": name], model) }
                                }
                                .buttonStyle(GlassButtonStyle()).fixedSize().disabled(tunnelName.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                            HStack(spacing: 8) {
                                field("túnel", $routeTunnel, minWidth: 70)
                                field("app.seudominio.com", $routeHost, minWidth: 110)
                                Button("Apontar DNS") {
                                    let name = routeTunnel, host = routeHost
                                    Task {
                                        if await center.act("Apontar \(host)", command: "cloudflare-action", ["action": "route-dns", "name": name, "hostname": host], model)?.ok == true {
                                            routeHost = ""
                                        }
                                    }
                                }
                                .buttonStyle(GlassButtonStyle()).fixedSize().disabled(routeTunnel.isEmpty || !validHostname(routeHost))
                            }
                            Text("Para o túnel servir algo, a regra de entrada (ingress) fica no config do cloudflared.").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                    .pane(14)
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            loadingText(.cloudflare).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - LAN Device Sheets

struct LanDeviceDraft: Identifiable {
    let id = UUID()
    var existing: LanDevice?
}

struct LanDeviceEditorSheet: View {
    var draft: LanDeviceDraft
    var theme: Theme
    var onSave: (String?, String, String?, String, String, Bool, String?, [String], [String]) async -> (ok: Bool, error: String?)
    @Environment(\.dismiss) private var dismiss

    @State private var deviceID: String
    @State private var name: String
    @State private var ip: String
    @State private var mac: String
    @State private var role: String
    @State private var wolCapable: Bool
    @State private var managedHost: String
    @State private var altIpsText: String
    @State private var altMacsText: String
    @State private var saving = false
    @State private var error: String?

    private let roles = [
        ("server", "Servidor"),
        ("workstation", "Estação"),
        ("bridge", "Bridge RPi"),
        ("gateway", "Roteador"),
        ("ap", "Access Point"),
        ("mobile", "Celular"),
        ("tv", "TV"),
        ("nas", "NAS"),
        ("iot", "IoT"),
        ("unknown", "Dispositivo"),
    ]

    init(draft: LanDeviceDraft, theme: Theme,
         onSave: @escaping (String?, String, String?, String, String, Bool, String?, [String], [String]) async -> (ok: Bool, error: String?)) {
        self.draft = draft
        self.theme = theme
        self.onSave = onSave
        let dev = draft.existing
        _deviceID = State(initialValue: dev?.id ?? "")
        _name = State(initialValue: dev?.name ?? "")
        _ip = State(initialValue: dev?.ip ?? "")
        _mac = State(initialValue: dev?.mac ?? "")
        _role = State(initialValue: dev?.role ?? "unknown")
        _wolCapable = State(initialValue: dev?.wolCapable ?? false)
        _managedHost = State(initialValue: dev?.managedHost ?? "")
        _altIpsText = State(initialValue: (dev?.altIps ?? []).joined(separator: ", "))
        _altMacsText = State(initialValue: (dev?.altMacs ?? []).joined(separator: ", "))
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !mac.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !saving
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(draft.existing == nil ? "Adicionar dispositivo LAN" : "Editar dispositivo LAN",
                      systemImage: "rectangle.connected.to.line.below")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
                if saving { ProgressView().controlSize(.small) }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Nome *").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("Ex.: MeuHomeLab", text: $name).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("MAC *").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("AA:BB:CC:DD:EE:FF", text: $mac).textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                GridRow {
                    Text("IP LAN").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("192.168.1.x", text: $ip).textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                GridRow {
                    Text("Papel").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Picker("Papel", selection: $role) {
                        ForEach(roles, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("Host gerenciado").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Picker("Host gerenciado", selection: $managedHost) {
                        Text("Nenhum").tag("")
                        Text("homelab").tag("homelab")
                        Text("mac").tag("mac")
                        Text("rpi").tag("rpi")
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("IPs alternativos").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("separados por vírgula", text: $altIpsText).textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                GridRow {
                    Text("MACs alternativos").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("separados por vírgula", text: $altMacsText).textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                GridRow {
                    Text("Wake-on-LAN").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Toggle("Suporta acordar via WoL", isOn: $wolCapable).toggleStyle(.switch).controlSize(.small)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(Neon.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Salvar") { Task { await submit() } }
                    .buttonStyle(.borderedProminent).tint(theme.accent)
                    .keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 440)
        .preferredColorScheme(.dark)
    }

    private func splitList(_ raw: String) -> [String] {
        raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func submit() async {
        saving = true
        error = nil
        let res = await onSave(
            deviceID.isEmpty ? nil : deviceID,
            name,
            ip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ip,
            mac,
            role,
            wolCapable,
            managedHost.isEmpty ? nil : managedHost,
            splitList(altIpsText),
            splitList(altMacsText)
        )
        saving = false
        if res.ok {
            dismiss()
        } else {
            error = res.error ?? "Não foi possível salvar."
        }
    }
}

struct FileVaultUnlockSheet: View {
    var device: LanDevice
    var theme: Theme
    var onUnlock: (String, String) async -> (ok: Bool, detail: String)
    @Environment(\.dismiss) private var dismiss

    @State private var username = NSUserName()
    @State private var password = ""
    @State private var working = false
    @State private var feedback: (text: String, isError: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Destravar FileVault — \(device.name)", systemImage: "lock.open.fill")
                    .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                Spacer()
                if working { ProgressView().controlSize(.small) }
            }
            Text("Envia a senha de pré-boot do FileVault via ponte do Raspberry Pi (\(device.ip ?? "Mac")). A senha é usada apenas nesta tentativa e nunca é gravada.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Usuário").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("usuario", text: $username).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Senha").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    SecureField("Senha do FileVault", text: $password).textFieldStyle(.roundedBorder)
                        .onSubmit { if !password.isEmpty && !working { Task { await submit() } } }
                }
            }
            if let feedback {
                Label(feedback.text, systemImage: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(feedback.isError ? Neon.amber : Neon.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Fechar") { password = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Destravar") { Task { await submit() } }
                    .buttonStyle(.borderedProminent).tint(Neon.amber)
                    .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 420)
        .preferredColorScheme(.dark)
        .onDisappear { password = "" }
    }

    private func submit() async {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = password
        password = ""
        working = true
        feedback = nil
        let result = await onUnlock(user, secret)
        working = false
        feedback = (result.detail, !result.ok)
        if result.ok {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            dismiss()
        }
    }
}

extension NetworkCenter.Tab: Equatable {}
