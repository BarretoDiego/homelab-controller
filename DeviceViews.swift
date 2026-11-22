import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Dedicated first-class views for PlayStation 4 (GoldHEN) and Smart TVs (Samsung Tizen / LG webOS),
// all bridged through the Raspberry Pi (`demo-rpi:7420`).

// MARK: - PS4 Dashboard

struct Ps4DashboardView: View {
    @ObservedObject var model: Model
    var theme: Theme
    var openSection: (MainSection) -> Void

    @State private var showKlog = false
    @State private var editorTarget: Ps4EditorTarget?
    @State private var appSearch = ""
    @State private var sendingPayload = false
    @State private var waking = false

    private var ps4: Ps4StatusResponse? { model.ps4Status }
    private var webdavURL: URL? {
        URL(string: ps4?.webdavUrl ?? "https://homelab.sua-tailnet.ts.net:8465")
    }

    private var stateBadge: (label: String, color: Color) {
        guard model.checkedOnce else { return ("Verificando…", .white.opacity(0.75)) }
        guard let ps4 else { return ("Offline", Neon.red) }
        if ps4.isStandby { return ("Repouso", Neon.amber) }
        if ps4.isAwake { return ("Acordado", Neon.green) }
        return ("Offline", Neon.red)
    }

    private var filteredApps: [String] {
        let all = ps4?.apps ?? []
        let q = appSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let wide = w >= 860

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .bottom) {
                        SectionHeader(kicker: model.env.name, title: "PlayStation 4")
                        Spacer()
                        Text(model.lastUpdate.map { "Atualizado " + $0.formatted(date: .omitted, time: .standard) } ?? "Verificando…")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).monospacedDigit()
                    }

                    if wide {
                        HStack(spacing: 14) {
                            healthCard.frame(maxWidth: .infinity)
                            portsCard.frame(width: min(max(w * 0.42, 320), 430))
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(spacing: 12) {
                            healthCard
                            portsCard
                        }
                    }

                    quickActionsRow(width: w)

                    if wide {
                        HStack(alignment: .top, spacing: 14) {
                            pluginsCard.frame(maxWidth: .infinity, minHeight: 210)
                            appsCard.frame(maxWidth: .infinity, minHeight: 210)
                        }
                    } else {
                        VStack(spacing: 12) {
                            pluginsCard
                            appsCard
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .sheet(isPresented: $showKlog) {
            Ps4KlogSheet(model: model, theme: theme)
        }
        .sheet(item: $editorTarget) { target in
            Ps4FileEditorSheet(model: model, path: target.path, initialContent: target.initialContent, theme: theme)
        }
    }

    private var healthCard: some View {
        let badge = stateBadge
        let ip = ps4?.ip ?? model.env.lanHost ?? "192.168.1.92"
        let mac = ps4?.mac ?? model.env.macAddress ?? "02:00:00:00:00:06"
        let fw = ps4?.firmware.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        let app = ps4?.runningApp.flatMap { $0.isEmpty ? nil : $0 }
        let pingText = ps4?.pingMs.map { String(format: "%.1f ms", $0) } ?? "—"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Estado ao vivo").font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                    HStack(spacing: 10) {
                        Text(badge.label)
                            .font(.system(size: 26, weight: .semibold, design: .rounded))
                            .foregroundStyle(badge.color)
                        if let hostName = ps4?.hostName, !hostName.isEmpty {
                            Text(hostName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.7))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(Color.white.opacity(0.1)))
                        }
                    }
                    HStack(spacing: 8) {
                        Label("Firmware \(fw)", systemImage: "cpu")
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Label(pingText, systemImage: "waveform.path.ecg").monospacedDigit()
                    }
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.78))
                }
                Spacer(minLength: 8)
                ZStack {
                    Circle().fill(LinearGradient(colors: [theme.accent.opacity(0.32), theme.glow.opacity(0.18)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 1.5)
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(badge.color)
                }
                .frame(width: 66, height: 66)
            }

            Divider().overlay(Color.white.opacity(0.1))

            HStack(spacing: 14) {
                Label(app ?? "Menu XMB / Nenhum jogo ativo", systemImage: app == nil ? "sparkles" : "play.circle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(app == nil ? Color.white.opacity(0.7) : theme.accent)
                    .lineLimit(1)
                Spacer()
                if ps4?.isAwake != true && model.checkedOnce {
                    Button {
                        Task { await wakePs4() }
                    } label: {
                        Label(waking ? "Acordando…" : "Acordar (DDP)", systemImage: "bolt.circle.fill")
                    }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(waking)
                }
            }

            HStack(spacing: 14) {
                Label("IP \(ip)", systemImage: "network")
                Label("MAC \(mac)", systemImage: "barcode")
                if let hostId = ps4?.hostId, !hostId.isEmpty {
                    Label("ID \(hostId)", systemImage: "tag")
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white.opacity(0.65))
            .textSelection(.enabled)
            .lineLimit(1)
        }
        .pane(16)
    }

    private var portsCard: some View {
        let ports = ps4?.ports
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Portas GoldHEN").font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                Spacer()
                if ps4?.ports.ftp == true {
                    Text("GoldHEN ativo")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Neon.green)
                } else if model.checkedOnce {
                    Text("FTP fechado")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Neon.amber)
                }
            }

            FlowLayout(spacing: 6) {
                Chip(text: "FTP 2121", state: model.checkedOnce ? (ports?.ftp ?? false) : nil)
                Chip(text: "BinLoader 9090", state: model.checkedOnce ? (ports?.binLoader ?? false) : nil)
                Chip(text: "Klog 3232", state: model.checkedOnce ? (ports?.klog ?? false) : nil)
                Chip(text: "Remote Play 9295", state: model.checkedOnce ? (ports?.remotePlay ?? false) : nil)
            }

            Spacer(minLength: 4)

            VStack(alignment: .leading, spacing: 4) {
                Text("WEBDAV / FINDER").font(.system(size: 10, weight: .semibold)).kerning(1).foregroundStyle(.white.opacity(0.5))
                HStack(spacing: 8) {
                    Text(webdavURL?.absoluteString ?? "https://homelab.sua-tailnet.ts.net:8465")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.accent)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        if let url = webdavURL {
                            copyToPasteboard(url.absoluteString)
                            model.notice = Model.Notice(text: "URL WebDAV copiada.", isError: false)
                        }
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.75)).help("Copiar URL WebDAV")
                }
            }
        }
        .pane(16)
    }

    @ViewBuilder
    private func quickActionsRow(width: CGFloat) -> some View {
        let ftpReady = ps4?.ports.ftp == true
        let binReady = ps4?.ports.binLoader == true
        let klogReady = ps4?.ports.klog == true

        let row = HStack(alignment: .top, spacing: 6) {
            QuickOrb(icon: "folder.fill", title: "Arquivos Finder", detail: "WebDAV HTTPS", theme: theme) {
                if let url = webdavURL { NSWorkspace.shared.open(url) }
            }
            QuickOrb(icon: "terminal.fill", title: "ps4 shell", detail: "abrir Terminal", theme: theme) {
                model.openPs4ShellTerminal()
            }
            QuickOrb(icon: "doc.text.magnifyingglass", title: "Ler Klog", detail: klogReady ? "porta :3232" : "kernel log", theme: theme) {
                showKlog = true
            }
            QuickOrb(icon: "arrow.up.doc.fill", title: sendingPayload ? "Enviando…" : "Enviar Payload",
                     detail: binReady ? ".bin/.elf :9090" : "BinLoader :9090",
                     theme: theme, enabled: !sendingPayload) {
                chooseAndSendPayload()
            }
            QuickOrb(icon: "slider.horizontal.3", title: "config.ini", detail: ftpReady ? "GoldHEN" : "editar FTP", theme: theme) {
                editorTarget = Ps4EditorTarget(path: "/data/GoldHEN/config.ini", initialContent: ps4?.configIni)
            }
            QuickOrb(icon: "arrow.clockwise", title: "Atualizar", detail: "sondar RPi", theme: theme, enabled: !model.refreshing) {
                Task { await model.refresh() }
            }
        }
        .padding(.horizontal, 6)

        if width < 780 {
            ScrollView(.horizontal, showsIndicators: false) {
                row.frame(minWidth: 740)
            }
            .frame(height: 92)
        } else {
            row.frame(height: 92)
        }
    }

    private var pluginsCard: some View {
        let plugins = ps4?.plugins ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Plugins GoldHEN", systemImage: "puzzlepiece.extension.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("\(plugins.count)")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(theme.accent.opacity(0.22)))
                    .foregroundStyle(theme.accent)
                Spacer()
                Button {
                    editorTarget = Ps4EditorTarget(path: "/data/GoldHEN/config.ini", initialContent: ps4?.configIni)
                } label: { Label("Editar config.ini", systemImage: "pencil") }
                    .buttonStyle(GlassButtonStyle())
                Button {
                    model.ps4FilesPath = "/data/GoldHEN/plugins"
                    openSection(.files)
                } label: { Image(systemName: "folder") }
                    .buttonStyle(GlassButtonStyle()).help("Abrir /data/GoldHEN/plugins em Arquivos")
            }

            Text("/data/GoldHEN/plugins")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))

            if plugins.isEmpty {
                Text(ps4?.ports.ftp == true ? "Nenhum plugin encontrado em /data/GoldHEN/plugins."
                     : "Ligue o servidor FTP do GoldHEN (porta 2121) para listar plugins.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 4)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(plugins, id: \.self) { plugin in
                            HStack(spacing: 8) {
                                Image(systemName: "cube.fill").font(.system(size: 11)).foregroundStyle(theme.accent)
                                Text(plugin).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
        .pane(16)
    }

    private var appsCard: some View {
        let count = ps4?.appsCount ?? (ps4?.apps.count ?? 0)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Apps & Jogos", systemImage: "square.grid.2x2.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(theme.accent.opacity(0.22)))
                    .foregroundStyle(theme.accent)
                Spacer()
                Button {
                    model.ps4FilesPath = "/user/app"
                    openSection(.files)
                } label: { Label("Explorar", systemImage: "folder") }
                    .buttonStyle(GlassButtonStyle())
            }

            HStack(spacing: 8) {
                Text("/user/app")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if !(ps4?.apps.isEmpty ?? true) {
                    TextField("Filtrar CUSA / app…", text: $appSearch)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .frame(width: 170)
                }
            }

            if filteredApps.isEmpty {
                Text((ps4?.apps.isEmpty ?? true)
                     ? (ps4?.ports.ftp == true ? "Nenhum título encontrado em /user/app."
                        : "Ligue o servidor FTP do GoldHEN (porta 2121) para listar jogos e apps.")
                     : "Nenhum item corresponde a \"\(appSearch)\".")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 4)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 6)], spacing: 6) {
                        ForEach(filteredApps, id: \.self) { app in
                            Button {
                                model.ps4FilesPath = "/user/app/\(app)"
                                openSection(.files)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "opticaldisc.fill").font(.system(size: 10)).foregroundStyle(theme.accent)
                                    Text(app).font(.system(size: 11.5, design: .monospaced)).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 9).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
        .pane(16)
    }

    private func wakePs4() async {
        waking = true
        defer { waking = false }
        guard let res = await model.ps4WakeDdp() else {
            model.notice = Model.Notice(text: "Raspberry Pi não respondeu ao comando wake-ddp.", isError: true)
            return
        }
        if res.ok {
            model.notice = Model.Notice(text: res.message ?? "Sinal DDP enviado para acordar o PS4.", isError: false)
        } else {
            model.notice = Model.Notice(text: res.error ?? "Não foi possível acordar o PS4 via DDP.", isError: true)
        }
    }

    private func chooseAndSendPayload() {
        let panel = NSOpenPanel()
        panel.title = "Escolher Payload GoldHEN (.bin / .elf)"
        panel.prompt = "Enviar para PS4 (:9090)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = []
        if let bin = UTType(filenameExtension: "bin") { types.append(bin) }
        if let elf = UTType(filenameExtension: "elf") { types.append(elf) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        panel.allowsOtherFileTypes = true
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            model.notice = Model.Notice(text: "Não foi possível ler o arquivo \(url.lastPathComponent).", isError: true)
            return
        }
        sendingPayload = true
        let name = url.lastPathComponent
        Task {
            let res = await model.ps4SendPayload(data: data)
            sendingPayload = false
            if let res, res.ok {
                model.notice = Model.Notice(text: res.message ?? "Payload \(name) (\(formatBytes(data.count))) enviado com sucesso.", isError: false)
            } else {
                model.notice = Model.Notice(text: res?.error ?? "Falha ao enviar payload \(name) (verifique BinLoader :9090).", isError: true)
            }
        }
    }
}

private struct Ps4EditorTarget: Identifiable, Equatable {
    var path: String
    var initialContent: String?
    var id: String { path }
}

// MARK: - PS4 Files Explorer (FTP)

struct Ps4FilesView: View {
    @ObservedObject var model: Model
    var theme: Theme

    @State private var currentPath = "/"
    @State private var parentPath = "/"
    @State private var entries: [Ps4FsEntry] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var search = ""
    @State private var editorTarget: Ps4EditorTarget?
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var busyOp = false

    private let shortcuts = [
        ("/", "Raiz"),
        ("/data/GoldHEN", "GoldHEN"),
        ("/data/GoldHEN/plugins", "Plugins"),
        ("/user/app", "Apps"),
        ("/user/home", "Home"),
    ]

    private var filteredEntries: [Ps4FsEntry] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? entries : entries.filter { $0.name.lowercased().contains(q) }
        return base.sorted { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                SectionHeader(kicker: model.env.name, title: "Arquivos PS4 (FTP)")
                Spacer()
                Button {
                    if let url = URL(string: model.ps4Status?.webdavUrl ?? "https://homelab.sua-tailnet.ts.net:8465") {
                        NSWorkspace.shared.open(url)
                    }
                } label: { Label("WebDAV Finder", systemImage: "folder") }
                    .buttonStyle(GlassButtonStyle())
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: { Label("Nova pasta", systemImage: "folder.badge.plus") }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(loading || busyOp)
                Button { Task { await load(currentPath) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(loading)
                    .help("Atualizar pasta")
            }

            // Quick shortcuts
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(shortcuts, id: \.0) { path, label in
                        let selected = currentPath == path
                        Button {
                            Task { await load(path) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.fill").font(.system(size: 10.5))
                                Text(label).font(.system(size: 12, weight: selected ? .semibold : .medium))
                            }
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(Capsule().fill(selected ? theme.accent.opacity(0.25) : Color.white.opacity(0.08)))
                            .overlay(Capsule().strokeBorder(selected ? theme.accent.opacity(0.6) : Color.white.opacity(0.14)))
                            .foregroundStyle(selected ? theme.accent : .white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Navigation bar
            HStack(spacing: 10) {
                Button {
                    Task { await load(parentPath) }
                } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(GlassButtonStyle())
                    .disabled(currentPath == "/" || loading)
                    .help("Pasta pai")

                Text(currentPath)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(1).truncationMode(.head)
                    .textSelection(.enabled)

                Spacer()

                if loading || busyOp {
                    ProgressView().controlSize(.small)
                }

                TextField("Filtrar…", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(width: 170)
            }

            // Listing pane
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Neon.amber)
                            .padding(12)
                    } else if !loading && filteredEntries.isEmpty {
                        Text(entries.isEmpty ? "Pasta vazia." : "Nenhum item corresponde ao filtro.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(12)
                    } else {
                        ForEach(filteredEntries) { entry in
                            ps4EntryRow(entry)
                        }
                    }
                }
            }
            .pane(10)
        }
        .task {
            let start = model.ps4FilesPath.isEmpty ? "/" : model.ps4FilesPath
            await load(start)
        }
        .onChange(of: model.ps4FilesPath) { target in
            if !target.isEmpty && target != currentPath {
                Task { await load(target) }
            }
        }
        .sheet(item: $editorTarget) { target in
            Ps4FileEditorSheet(model: model, path: target.path, initialContent: target.initialContent, theme: theme)
        }
        .sheet(isPresented: $showNewFolder) {
            VStack(alignment: .leading, spacing: 14) {
                Label("Nova pasta no PS4", systemImage: "folder.badge.plus")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Text("Será criada dentro de \(currentPath)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                TextField("Nome da pasta", text: $newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await createFolder() } }
                HStack {
                    Spacer()
                    Button("Cancelar") { showNewFolder = false }.keyboardShortcut(.cancelAction)
                    Button("Criar") { Task { await createFolder() } }
                        .buttonStyle(.borderedProminent).tint(theme.accent)
                        .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busyOp)
                }
            }
            .padding(20)
            .frame(width: 380)
            .preferredColorScheme(.dark)
        }
    }

    private func ps4EntryRow(_ entry: Ps4FsEntry) -> some View {
        HStack(spacing: 9) {
            Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                .foregroundStyle(entry.isDir ? theme.accent : Color.white.opacity(0.72))
                .frame(width: 18)

            Text(entry.name)
                .font(.system(size: 13))
                .lineLimit(1).truncationMode(.middle)

            Spacer(minLength: 8)

            if let mod = entry.modified, !mod.isEmpty {
                Text(mod)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
            }

            if !entry.isDir {
                Text(formatBytes(entry.size))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(minWidth: 64, alignment: .trailing)

                Button {
                    editorTarget = Ps4EditorTarget(path: entry.path, initialContent: nil)
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.75))
                .help("Abrir / editar arquivo")
            }

            Button {
                confirmDelete(entry)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain).foregroundStyle(Neon.red.opacity(0.85))
            .help("Apagar \(entry.name)")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.03)))
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isDir {
                Task { await load(entry.path) }
            } else {
                editorTarget = Ps4EditorTarget(path: entry.path, initialContent: nil)
            }
        }
        .contextMenu {
            Button(entry.isDir ? "Abrir pasta" : "Abrir / Editar") {
                if entry.isDir { Task { await load(entry.path) } }
                else { editorTarget = Ps4EditorTarget(path: entry.path, initialContent: nil) }
            }
            Button("Copiar caminho") {
                copyToPasteboard(entry.path)
                model.notice = Model.Notice(text: "Caminho copiado.", isError: false)
            }
            Divider()
            Button("Apagar…", role: .destructive) { confirmDelete(entry) }
        }
    }

    private func load(_ path: String) async {
        loading = true
        errorText = nil
        let target = path.isEmpty ? "/" : path
        let res = await model.ps4List(path: target)
        loading = false
        guard let res else {
            errorText = "Raspberry Pi não respondeu ao listar \(target)."
            return
        }
        if res.ok {
            currentPath = res.path
            model.ps4FilesPath = res.path
            parentPath = res.parent ?? (res.path == "/" ? "/" : (res.path as NSString).deletingLastPathComponent)
            if parentPath.isEmpty { parentPath = "/" }
            entries = res.entries
        } else {
            errorText = res.error ?? "Erro ao listar \(target) (verifique se o FTP GoldHEN :2121 está ativo)."
        }
    }

    private func createFolder() async {
        let clean = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.contains("/") else { return }
        let newPath = joinPath(currentPath, clean)
        busyOp = true
        let res = await model.ps4Mkdir(path: newPath)
        busyOp = false
        showNewFolder = false
        if res?.ok == true {
            model.notice = Model.Notice(text: "Pasta \(clean) criada.", isError: false)
            await load(currentPath)
        } else {
            model.notice = Model.Notice(text: res?.error ?? "Não foi possível criar a pasta \(clean).", isError: true)
        }
    }

    private func confirmDelete(_ entry: Ps4FsEntry) {
        let kind = entry.isDir ? "a pasta" : "o arquivo"
        guard confirmAlert("Apagar \(kind) \"\(entry.name)\" no PS4?",
                           "Caminho: \(entry.path)\nEsta ação remove o item diretamente via FTP no PS4.",
                           button: "Apagar") else { return }
        Task {
            busyOp = true
            let res = await model.ps4Delete(path: entry.path)
            busyOp = false
            if res?.ok == true {
                model.notice = Model.Notice(text: "\(entry.name) removido.", isError: false)
                await load(currentPath)
            } else {
                model.notice = Model.Notice(text: res?.error ?? "Não foi possível apagar \(entry.name).", isError: true)
            }
        }
    }
}

// MARK: - PS4 Sheets (Klog & File Editor)

struct Ps4KlogSheet: View {
    @ObservedObject var model: Model
    var theme: Theme
    @Environment(\.dismiss) private var dismiss

    @State private var duration: Double = 2.5
    @State private var loading = false
    @State private var output = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Kernel Log do PS4 (klog :3232)", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
                Picker("Captura", selection: $duration) {
                    Text("1.5s").tag(1.5)
                    Text("2.5s").tag(2.5)
                    Text("4.5s").tag(4.5)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                if loading { ProgressView().controlSize(.small) }
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5)).foregroundStyle(Neon.amber)
            }

            ScrollView {
                Text(output.isEmpty ? (loading ? "Conectando na porta :3232 do PS4…" : "Nenhuma saída capturada.") : output)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(minHeight: 300, maxHeight: 420)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.45)))

            HStack {
                Button {
                    copyToPasteboard(output)
                    model.notice = Model.Notice(text: "Klog copiado para a área de transferência.", isError: false)
                } label: { Label("Copiar", systemImage: "doc.on.doc") }
                    .disabled(output.isEmpty)
                Spacer()
                Button("Ler novamente") { Task { await fetch() } }
                    .disabled(loading)
                Button("Fechar") { dismiss() }
                    .buttonStyle(.borderedProminent).tint(theme.accent)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 680)
        .preferredColorScheme(.dark)
        .task { await fetch() }
    }

    private func fetch() async {
        loading = true
        error = nil
        let res = await model.ps4FetchKlog(seconds: duration)
        loading = false
        guard let res else {
            error = "Raspberry Pi não respondeu ao ler o Klog."
            return
        }
        if res.ok {
            output = res.output ?? res.message ?? ""
        } else {
            error = res.error ?? "Falha ao ler Klog (verifique se o servidor Klog :3232 está ativado no GoldHEN)."
        }
    }
}

struct Ps4FileEditorSheet: View {
    @ObservedObject var model: Model
    var path: String
    var initialContent: String?
    var theme: Theme
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var original = ""
    @State private var loading = true
    @State private var saving = false
    @State private var truncated = false
    @State private var feedback: (text: String, isError: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text((path as NSString).lastPathComponent)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                    Text(path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if loading || saving { ProgressView().controlSize(.small) }
            }

            if truncated {
                Label("Arquivo grande truncado na leitura; evite salvar para não perder o restante.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5)).foregroundStyle(Neon.amber)
            }

            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.45)))
                .frame(minHeight: 320, maxHeight: 440)
                .disabled(loading || saving)

            HStack(spacing: 10) {
                if let feedback {
                    Label(feedback.text, systemImage: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(feedback.isError ? Neon.amber : Neon.green)
                        .lineLimit(2)
                }
                Spacer()
                Button("Desfazer") { text = original }
                    .disabled(text == original || loading || saving)
                Button("Fechar") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Salvar no PS4") { Task { await save() } }
                    .buttonStyle(.borderedProminent).tint(theme.accent)
                    .disabled(text == original || loading || saving || truncated)
                    .keyboardShortcut("s")
            }
        }
        .padding(20)
        .frame(width: 680)
        .preferredColorScheme(.dark)
        .task { await loadFile() }
    }

    private func loadFile() async {
        loading = true
        feedback = nil
        let res = await model.ps4ReadFile(path: path)
        loading = false
        if let res, res.ok {
            text = res.content ?? ""
            original = text
            truncated = res.truncated
        } else if let initial = initialContent, !initial.isEmpty {
            text = initial
            original = initial
            feedback = ("Carregado do cache de status; FTP indisponível agora.", true)
        } else {
            feedback = (res?.error ?? "Não foi possível ler \(path) via FTP.", true)
        }
    }

    private func save() async {
        saving = true
        feedback = nil
        let res = await model.ps4WriteFile(path: path, content: text)
        saving = false
        if res?.ok == true {
            original = text
            feedback = ("Salvo no PS4 com sucesso.", false)
            model.notice = Model.Notice(text: "\((path as NSString).lastPathComponent) salvo no PS4.", isError: false)
        } else {
            feedback = (res?.error ?? "Falha ao gravar \(path) no PS4.", true)
        }
    }
}

// MARK: - Smart TV Dashboard & Remote Control

struct TvDashboardView: View {
    @ObservedObject var model: Model
    var theme: Theme

    @State private var busyAction: String?
    @State private var feedback: (text: String, isError: Bool)?
    @State private var toastText = ""

    private var tv: TvStatusResponse? { model.tvStatus }
    private var brand: String { (tv?.brand ?? model.env.tvBrand ?? "samsung").lowercased() }
    private var isLG: Bool { brand == "lg" }
    private var apps: [TvAppShortcut] {
        let list = tv?.apps ?? []
        return list.isEmpty ? TvAppShortcut.defaults : list
    }
    private var inputs: [TvInputShortcut] {
        let list = tv?.inputs ?? []
        return list.isEmpty ? TvInputShortcut.defaults : list
    }

    private var showPairingBanner: Bool {
        model.tvNeedsPairing || (model.checkedOnce && tv?.online == true && tv?.paired == false)
    }

    private var powerBadge: (label: String, color: Color) {
        guard model.checkedOnce else { return ("Verificando…", .white.opacity(0.75)) }
        guard let tv else { return ("Offline", Neon.red) }
        if tv.isStandby { return ("Standby", Neon.amber) }
        if tv.online && tv.normalizedPower != "off" && tv.normalizedPower != "offline" {
            return (tv.powerTitle, Neon.green)
        }
        return ("Offline", Neon.red)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let wide = w >= 860

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .bottom) {
                        SectionHeader(kicker: model.env.name, title: "Controle Smart TV")
                        Spacer()
                        Text(model.lastUpdate.map { "Atualizado " + $0.formatted(date: .omitted, time: .standard) } ?? "Verificando…")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).monospacedDigit()
                    }

                    if showPairingBanner {
                        pairingBanner
                    }

                    statusAndPowerRow(wide: wide)

                    if let feedback {
                        HStack(spacing: 8) {
                            Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            Text(feedback.text).lineLimit(2)
                            Spacer()
                            Button { self.feedback = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(feedback.isError ? Neon.amber : Neon.green)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.32)))
                    }

                    if wide {
                        HStack(alignment: .top, spacing: 14) {
                            remoteControlCard.frame(width: min(max(w * 0.44, 340), 420))
                            VStack(spacing: 14) {
                                appsCard
                                inputsCard
                                if isLG { toastCard }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(spacing: 14) {
                            remoteControlCard
                            appsCard
                            inputsCard
                            if isLG { toastCard }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private var pairingBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Neon.amber)
            VStack(alignment: .leading, spacing: 2) {
                Text("Pareamento necessário")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Neon.amber)
                Text("Clique em **Parear TV** e aceite o pedido de autorização que aparecerá na tela da TV.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Spacer()
            Button {
                Task { await pairTv() }
            } label: {
                HStack(spacing: 6) {
                    if busyAction == "pair" { ProgressView().controlSize(.small) }
                    Label(busyAction == "pair" ? "Aceite na TV…" : "Parear TV", systemImage: "tv.badge.wifi")
                }
            }
            .buttonStyle(NeonButtonStyle())
            .disabled(busyAction != nil)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Neon.amber.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Neon.amber.opacity(0.45), lineWidth: 1))
    }

    @ViewBuilder
    private func statusAndPowerRow(wide: Bool) -> some View {
        let badge = powerBadge
        let tvName = tv?.name.flatMap { $0.isEmpty ? nil : $0 } ?? model.env.name
        let tvModel = tv?.model.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        let tvOS = tv?.os.flatMap { $0.isEmpty ? nil : $0 } ?? (isLG ? "webOS" : "Tizen")
        let ip = tv?.ip ?? model.env.lanHost ?? "—"
        let mac = tv?.mac ?? model.env.macAddress ?? "—"
        let pingText = tv?.pingMs.map { String(format: "%.1f ms", $0) } ?? "—"
        let paired = tv?.paired == true

        let statusCard = VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(tvName).font(.system(size: 18, weight: .bold, design: .rounded)).lineLimit(1)
                        Text(badge.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(badge.color)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(badge.color.opacity(0.18)))
                        Text(paired ? "Pareada" : "Não pareada")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(paired ? Neon.green : Neon.amber)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill((paired ? Neon.green : Neon.amber).opacity(0.16)))
                    }
                    HStack(spacing: 8) {
                        Label(tvModel, systemImage: "tv")
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Text(tvOS)
                        if let res = tv?.resolution, !res.isEmpty {
                            Text("·").foregroundStyle(.white.opacity(0.4))
                            Text(res)
                        }
                        Text("·").foregroundStyle(.white.opacity(0.4))
                        Label(pingText, systemImage: "waveform.path.ecg").monospacedDigit()
                    }
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                }
                Spacer(minLength: 6)
                Button {
                    Task { await pairTv() }
                } label: {
                    HStack(spacing: 6) {
                        if busyAction == "pair" { ProgressView().controlSize(.mini) }
                        Label(busyAction == "pair" ? "Aguardando TV…" : "Parear TV", systemImage: "link")
                    }
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(busyAction != nil)
            }

            HStack(spacing: 14) {
                Label("IP \(ip)", systemImage: "network")
                Label("MAC \(mac)", systemImage: "barcode")
                if let vol = tv?.volume {
                    Label(tv?.muted == true ? "Mudo (\(vol)%)" : "Vol \(vol)%",
                          systemImage: tv?.muted == true ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                if let app = tv?.currentApp, !app.isEmpty {
                    Label(app, systemImage: "app.fill")
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white.opacity(0.65))
            .textSelection(.enabled)
            .lineLimit(1)
        }
        .pane(16)

        let powerCard = VStack(alignment: .leading, spacing: 10) {
            Text("Energia").font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
            HStack(spacing: 10) {
                Button {
                    Task { await sendTv(action: "wake", label: "Ligar (WoL)") }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "bolt.circle.fill").font(.system(size: 20)).foregroundStyle(Neon.green)
                        Text("Ligar (WoL)").font(.system(size: 12, weight: .semibold))
                        Text("via RPi").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Neon.green.opacity(0.14)))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Neon.green.opacity(0.38)))
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)

                Button {
                    Task { await sendTv(action: "power-off", label: "Desligar TV") }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "power").font(.system(size: 20)).foregroundStyle(Neon.red)
                        Text("Desligar").font(.system(size: 12, weight: .semibold))
                        Text(isLG ? "SSAP" : "Tizen").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Neon.red.opacity(0.14)))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Neon.red.opacity(0.38)))
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)
            }
        }
        .pane(16)

        if wide {
            HStack(spacing: 14) {
                statusCard.frame(maxWidth: .infinity)
                powerCard.frame(width: 260)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 12) {
                statusCard
                powerCard
            }
        }
    }

    // MARK: Remote Control Pad

    private var remoteControlCard: some View {
        VStack(spacing: 16) {
            HStack {
                Label("Controle Remoto", systemImage: "av.remote.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if let busyAction {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(busyAction).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                    }
                }
            }

            // Top row: Back, Home, Source
            HStack(spacing: 10) {
                remotePillButton(title: "Voltar", icon: "arrow.uturn.backward") {
                    await sendTv(action: "key", key: "BACK", label: "Voltar")
                }
                remotePillButton(title: "Home", icon: "house.fill") {
                    await sendTv(action: "key", key: "HOME", label: "Home")
                }
                remotePillButton(title: "Source", icon: "rectangle.on.rectangle.angled") {
                    await sendTv(action: "key", key: "SOURCE", label: "Source / HDMI")
                }
            }

            // D-Pad
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color.white.opacity(0.12), Color.black.opacity(0.28)],
                                         center: .center, startRadius: 10, endRadius: 96))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                    .frame(width: 186, height: 186)

                VStack(spacing: 10) {
                    dpadArrow("chevron.up", help: "Cima") {
                        await sendTv(action: "key", key: "UP", label: "Cima")
                    }
                    HStack(spacing: 10) {
                        dpadArrow("chevron.left", help: "Esquerda") {
                            await sendTv(action: "key", key: "LEFT", label: "Esquerda")
                        }
                        Button {
                            Task { await sendTv(action: "key", key: "ENTER", label: "OK") }
                        } label: {
                            GlassSphere(theme: theme, diameter: 58, bright: false) {
                                Text("OK")
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                            }
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                        }
                        .buttonStyle(OrbPressStyle())
                        .disabled(busyAction != nil)
                        .help("Confirmar / OK")

                        dpadArrow("chevron.right", help: "Direita") {
                            await sendTv(action: "key", key: "RIGHT", label: "Direita")
                        }
                    }
                    dpadArrow("chevron.down", help: "Baixo") {
                        await sendTv(action: "key", key: "DOWN", label: "Baixo")
                    }
                }
            }
            .padding(.vertical, 2)

            // Volume, Media, Channel
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    remoteKeyButton(title: "Vol −", icon: "speaker.wave.1.fill") {
                        await sendTv(action: "volume-down", label: "Volume −")
                    }
                    remoteKeyButton(title: "Mute", icon: "speaker.slash.fill", tint: Neon.amber) {
                        await sendTv(action: "mute", label: "Mudo")
                    }
                    remoteKeyButton(title: "Vol +", icon: "speaker.wave.3.fill") {
                        await sendTv(action: "volume-up", label: "Volume +")
                    }
                }

                HStack(spacing: 8) {
                    remoteKeyButton(title: "Play", icon: "play.fill") {
                        await sendTv(action: "key", key: "PLAY", label: "Play")
                    }
                    remoteKeyButton(title: "Pause", icon: "pause.fill") {
                        await sendTv(action: "key", key: "PAUSE", label: "Pause")
                    }
                    remoteKeyButton(title: "CH −", icon: "chevron.down.circle") {
                        await sendTv(action: "key", key: "CHDOWN", label: "Canal −")
                    }
                    remoteKeyButton(title: "CH +", icon: "chevron.up.circle") {
                        await sendTv(action: "key", key: "CHUP", label: "Canal +")
                    }
                }
            }
        }
        .pane(18)
    }

    private func dpadArrow(_ icon: String, help: String, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.white.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(OrbPressStyle())
        .disabled(busyAction != nil)
        .help(help)
    }

    private func remotePillButton(title: String, icon: String, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.11)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.2)))
        }
        .buttonStyle(OrbPressStyle())
        .disabled(busyAction != nil)
    }

    private func remoteKeyButton(title: String, icon: String, tint: Color? = nil, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(tint ?? .white)
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.18)))
        }
        .buttonStyle(OrbPressStyle())
        .disabled(busyAction != nil)
    }

    // MARK: Apps & HDMI Inputs

    private var appsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Atalhos de Apps", systemImage: "square.grid.2x2.fill")
                .font(.system(size: 13.5, weight: .semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 8)], spacing: 8) {
                ForEach(apps) { app in
                    Button {
                        Task { await sendTv(action: "launch-app", appId: app.id, label: "Abrir \(app.name)") }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: appSymbol(app))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(appColor(app))
                                .frame(width: 18)
                            Text(app.name)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.09)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(OrbPressStyle())
                    .disabled(busyAction != nil)
                }
            }
        }
        .pane(16)
    }

    private var inputsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Entradas HDMI", systemImage: "cable.connector")
                .font(.system(size: 13.5, weight: .semibold))
            HStack(spacing: 8) {
                ForEach(inputs) { input in
                    Button {
                        Task { await sendTv(action: "set-input", inputId: input.id, label: input.name) }
                    } label: {
                        Label(input.name, systemImage: "hdmiport.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.09)))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(OrbPressStyle())
                    .disabled(busyAction != nil)
                }
            }
        }
        .pane(16)
    }

    private var toastCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notificação na tela (webOS)", systemImage: "bubble.left.and.text.bubble.right.fill")
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 8) {
                TextField("Mensagem para exibir na TV…", text: $toastText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit {
                        let msg = toastText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !msg.isEmpty else { return }
                        toastText = ""
                        Task { await sendTv(action: "toast", message: msg, label: "Enviar aviso") }
                    }
                Button("Enviar") {
                    let msg = toastText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !msg.isEmpty else { return }
                    toastText = ""
                    Task { await sendTv(action: "toast", message: msg, label: "Enviar aviso") }
                }
                .buttonStyle(GlassButtonStyle())
                .disabled(toastText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busyAction != nil)
            }
        }
        .pane(16)
    }

    private func appSymbol(_ app: TvAppShortcut) -> String {
        switch app.id.lowercased() {
        case "youtube": return "play.rectangle.fill"
        case "netflix": return "film.fill"
        case "prime": return "play.tv.fill"
        case "disney": return "sparkles.tv.fill"
        case "spotify": return "music.note"
        case "globoplay": return "dot.radiowaves.left.and.right"
        case "twitch": return "gamecontroller.fill"
        case "browser": return "globe"
        default: return "app.fill"
        }
    }

    private func appColor(_ app: TvAppShortcut) -> Color {
        switch app.id.lowercased() {
        case "youtube": return Neon.red
        case "netflix": return Color(red: 0.95, green: 0.16, blue: 0.22)
        case "prime": return Neon.cyan
        case "disney": return Color(red: 0.45, green: 0.65, blue: 1.0)
        case "spotify": return Neon.green
        case "globoplay": return Neon.amber
        case "twitch": return Neon.violet
        default: return theme.accent
        }
    }

    private func pairTv() async {
        busyAction = "pair"
        feedback = ("Pedido de pareamento enviado. Aceite o aviso na tela da TV…", false)
        let res = await model.runTvAction(action: "pair")
        busyAction = nil
        guard let res else {
            feedback = ("Raspberry Pi não respondeu ao pedido de pareamento.", true)
            return
        }
        if res.ok || res.paired == true {
            feedback = (res.message ?? "TV pareada com sucesso!", false)
            model.notice = Model.Notice(text: "\(model.env.name) pareada.", isError: false)
            await model.refresh()
        } else {
            feedback = (res.error ?? res.message ?? "Pareamento não concluído. Verifique se a TV está ligada e aceite o aviso na tela.", true)
        }
    }

    private func sendTv(action: String, key: String? = nil, appId: String? = nil,
                        inputId: String? = nil, message: String? = nil, label: String) async {
        busyAction = label
        let res = await model.runTvAction(action: action, key: key, appId: appId, inputId: inputId, message: message)
        busyAction = nil
        guard let res else {
            feedback = ("\(label): Raspberry Pi não respondeu.", true)
            return
        }
        if res.needsPairing == true {
            feedback = (res.error ?? "A TV precisa ser pareada. Clique em Parear TV e aceite na tela.", true)
            return
        }
        if res.ok {
            feedback = (res.message ?? "\(label): enviado.", false)
            if action == "wake" || action == "power-off" {
                Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await model.refresh()
                }
            }
        } else {
            feedback = (res.error ?? res.message ?? "\(label) falhou.", true)
        }
    }
}
