import Foundation

// `HomeLab selftest`: scenario checks for the pure code. Opens no connection.

func runSelfTest() -> Int32 {
    var failures = 0
    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        print((ok ? "ok   " : "FAIL ") + name + (ok ? "" : "  → " + detail()))
        if !ok { failures += 1 }
    }
    let env = HostEnvironment(
        id: HostEnvironment.legacyID, name: "Home Lab", rdpHost: "lab.example.ts.net", sshTargets: ["lab-ts", "lab"],
        sessionPort: 3390, sessionFingerprint: "aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44",
        loginPort: 3389, loginFingerprint: "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0",
        smbURL: "smb://192.0.2.10/home", lanHost: "192.0.2.10", tailscaleName: "lab")
    let host = env.rdpHost
    // Main ultrawide plus a second display to its right, as SDL reports them.
    let wide = LocalDisplay(id: 1, name: "LC34G55T", originX: 0, originY: 0, size: PixelSize(3440, 1440),
                            usableOriginX: 0, usableOriginY: 53, usable: PixelSize(3440, 1317))
    let side = LocalDisplay(id: 2, name: "LF27T35", originX: 3440, originY: 206, size: PixelSize(1920, 1080),
                            usableOriginX: 3440, usableOriginY: 234, usable: PixelSize(1920, 1052))
    func plan(_ target: Target = .session, _ mode: ScreenMode = .virtual, _ size: SizeChoice = .fit,
              _ displays: [LocalDisplay], host: PixelSize? = nil, clipboard: Bool = false) -> ConnectPlan {
        ConnectPlan(endpoint: env.endpoint(target)!, target: target, mode: mode, size: size, displays: displays,
                    hostMonitor: host, clipboard: clipboard)
    }
    func args(_ p: ConnectPlan) -> [String] { (try? freerdpArguments(p)) ?? [] }

    // Headless host, virtual screen sized to the Mac display.
    var a = args(plan(.session, .virtual, .fit, [wide]))
    check("virtual/fit uses the display's usable area", a.contains("/size:3440x1316"), "\(a)")
    check("virtual/fit resizes with the window", a.contains("+dynamic-resolution") && !a.contains("/smart-sizing"), "\(a)")
    check("virtual/fit opens on the chosen display", a.contains("/window-position:0x53"), "\(a)")
    check("session uses port and pin 3390", a.contains("/v:\(host):3390")
          && a.contains("/cert:deny,fingerprint:sha256:" + env.sessionFingerprint), "\(a)")
    check("NLA and stdin credentials are kept", a.contains("/sec:nla") && a.contains("/from-stdin")
          && !a.contains { $0.hasPrefix("/p:") || $0.hasPrefix("/u:") }, "\(a)")
    check("clipboard is off by default", a.contains("-clipboard") && !a.contains("+clipboard"), "\(a)")
    a = args(plan(.session, .virtual, .fit, [wide], clipboard: true))
    check("clipboard toggle", a.contains("+clipboard") && !a.contains("-clipboard"), "\(a)")

    // Different resolutions, second display.
    a = args(plan(.session, .virtual, .fixed(PixelSize(1280, 720)), [side]))
    check("fixed size is centred on the second display", a.contains("/size:1280x720")
          && a.contains("/window-position:3760x400"), "\(a)")
    a = args(plan(.session, .virtual, .fixed(PixelSize(2560, 1440)), [side]))
    check("fixed size larger than the display stays on it", a.contains("/size:2560x1440")
          && a.contains("/window-position:3440x234"), "\(a)")
    a = args(plan(.session, .virtual, .fixed(PixelSize(1367, 769)), [side]))
    check("odd dimensions are rounded down to even", a.contains("/size:1366x768"), "\(a)")
    a = args(plan(.session, .virtual, .fullscreen, [side]))
    check("fullscreen targets the chosen display", a.contains("+f") && a.contains("/monitors:2")
          && a.contains("/size:1920x1080") && a.contains("+dynamic-resolution")
          && !a.contains { $0.hasPrefix("/window-position") }, "\(a)")

    // Host with a physical monitor: mirror it at its own resolution.
    a = args(plan(.session, .mirror, .fit, [wide], host: PixelSize(1920, 1080)))
    check("mirror opens at the host monitor's size when it fits", a.contains("/size:1920x1080")
          && a.contains("/window-position:760x171"), "\(a)")
    check("mirror scales instead of resizing the host", a.contains("/smart-sizing")
          && !a.contains("+dynamic-resolution"), "\(a)")
    a = args(plan(.session, .mirror, .fit, [side], host: PixelSize(3840, 2160)))
    check("mirror of a larger host monitor keeps its aspect ratio", a.contains("/size:1870x1052"), "\(a)")
    a = args(plan(.session, .mirror, .fullscreen, [side], host: PixelSize(2560, 1440)))
    check("mirror fullscreen", a.contains("+f") && a.contains("/monitors:2") && a.contains("/smart-sizing"), "\(a)")
    var refusal: PlanError?
    do { _ = try freerdpArguments(plan(.session, .mirror, .fit, [wide])) } catch { refusal = error as? PlanError }
    check("mirror without a host monitor is refused", refusal == .mirrorNeedsHostMonitor)

    // Remote login never mirrors, whatever the stored mode says.
    a = args(plan(.login, .mirror, .fit, [wide]))
    check("login ignores mirror mode", a.contains("+dynamic-resolution") && !a.contains("/smart-sizing")
          && a.contains("/v:\(host):3389")
          && a.contains("/cert:deny,fingerprint:sha256:" + (env.loginFingerprint ?? "")), "\(a)")

    // Several Mac displays: one virtual screen each.
    a = args(plan(.session, .virtual, .fixed(PixelSize(1280, 720)), [wide, side]))
    check("two displays open as multimon fullscreen", a.contains("/multimon") && a.contains("/monitors:1,2")
          && a.contains("+f") && a.contains("+dynamic-resolution"), "\(a)")
    check("two displays ignore the single-window size",
          !a.contains { $0.hasPrefix("/size:") || $0.hasPrefix("/window-position") }, "\(a)")
    a = args(plan(.login, .virtual, .fit, [wide, side]))
    check("login also supports two displays", a.contains("/multimon") && a.contains("/v:\(host):3389"), "\(a)")
    a = args(plan(.session, .mirror, .fit, [wide, side], host: PixelSize(1920, 1080)))
    check("mirror stays on the first display only", !a.contains("/multimon") && a.contains("/smart-sizing"), "\(a)")
    var noDisplay: PlanError?
    do { _ = try freerdpArguments(plan(.session, .virtual, .fit, [])) } catch { noDisplay = error as? PlanError }
    check("no local display is refused", noDisplay == .noLocalDisplay)

    // Environments.
    let legacy = env.endpoint(.session)!
    check("original environment keeps the Keychain items of the first helper",
          legacy.keychainService == "com.codex.homelab-rdp.v1.3390" && legacy.keychainAccount == "endpoint-3390"
          && env.endpoint(.login)?.keychainService == "com.codex.homelab-rdp.v1.3389")
    var other = env
    other.id = "estudio"; other.name = "Estúdio"; other.rdpHost = "10.0.0.9"; other.sessionPort = 3391
    other.loginPort = nil; other.loginFingerprint = nil
    let otherEndpoint = other.endpoint(.session)!
    check("each environment has its own Keychain items and address",
          otherEndpoint.keychainService == "com.codex.homelab-rdp.v2.estudio.session" && otherEndpoint.host == "10.0.0.9"
          && otherEndpoint.port == 3391 && other.linuxPasswordService != env.linuxPasswordService)
    check("environment without remote login offers only the session", other.targets == [.session]
          && other.endpoint(.login) == nil && env.targets == [.session, .login])
    a = (try? freerdpArguments(ConnectPlan(endpoint: otherEndpoint, target: .session, mode: .virtual, size: .fit,
                                           displays: [wide], hostMonitor: nil, clipboard: false))) ?? []
    check("plan dials the selected environment", a.contains("/v:10.0.0.9:3391") && a.contains("/t:Estúdio — sessão atual"), "\(a)")
    let encoded = try? JSONEncoder().encode([env, other])
    check("environments survive a save and load",
          encoded.flatMap { try? JSONDecoder().decode([HostEnvironment].self, from: $0) } == [env, other])

    let pin = "aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44"
    check("fingerprint: colon and upper-case forms are accepted",
          normalizeFingerprint("AA:11:BB:22:CC:33:DD:44:EE:55:FF:66:AA:11:BB:22:CC:33:DD:44:EE:55:FF:66:AA:11:BB:22:CC:33:DD:44") == pin
          && normalizeFingerprint(pin) == pin)
    check("fingerprint: wrong length or junk is refused", normalizeFingerprint("") == nil
          && normalizeFingerprint(String(pin.dropLast())) == nil && normalizeFingerprint(pin + "00") == nil
          && normalizeFingerprint("sha256:" + pin) == nil && normalizeFingerprint(String(pin.dropLast()) + "g") == nil)
    check("ssh target: aliases, user@host and addresses", validSSHTarget("homelab-mesh") && validSSHTarget("ana@10.0.0.9")
          && validSSHTarget("me@host.tail.ts.net") && validSSHTarget("user@[fe80::1]"))
    check("ssh target: options, spaces and shell characters are refused", !validSSHTarget("-oProxyCommand=x")
          && !validSSHTarget("") && !validSSHTarget("a b") && !validSSHTarget("host;rm") && !validSSHTarget("a@b@c")
          && !validSSHTarget("host$(x)") && !validSSHTarget(String(repeating: "a", count: 300)))
    check("slug: accents, spaces and collisions", slug("Estúdio São Paulo", taken: []) == "estudio-sao-paulo"
          && slug("Estúdio", taken: ["estudio"]) == "estudio-2" && slug("Estúdio", taken: ["estudio", "estudio-2"]) == "estudio-3"
          && slug("!!!", taken: []) == "ambiente" && slug("default", taken: []) == "default-2")

    // Host script transport.
    let input = String(data: hostScriptInput(script: "print(1)\n", parameters: ["password": "a\"b\n$c", "n": 2]), encoding: .utf8) ?? ""
    let firstLine = input.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    let payload = firstLine.dropFirst("HOMELAB_PARAMS = \"".count).dropLast()
    let decoded = Data(base64Encoded: String(payload)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    check("host script: parameters travel base64 on the first line", firstLine.hasPrefix("HOMELAB_PARAMS = \"")
          && decoded?["password"] as? String == "a\"b\n$c" && decoded?["n"] as? Int == 2 && input.hasSuffix("print(1)\n"))
    check("host script: a secret never appears in clear", !input.contains("a\"b"))

    // Parsing and persistence.
    check("size parser accepts WxH", PixelSize("1920x1080") == PixelSize(1920, 1080) && PixelSize("3440X1440") != nil)
    check("size parser rejects junk", PixelSize("") == nil && PixelSize("1920") == nil && PixelSize("0x0") == nil
          && PixelSize("99999x1080") == nil && PixelSize("axb") == nil && PixelSize("1920x1080x2") == nil)
    check("size choice round-trips", [SizeChoice.fit, .fullscreen, .fixed(PixelSize(1600, 900))]
        .allSatisfy { SizeChoice(storage: $0.storage) == $0 })
    check("unknown stored size falls back to fit", SizeChoice(storage: "garbage") == .fit)

    let listed = parseMonitorList("listing 2 monitors:\n     * [1] [LC34G55T] 3440x1440\t+0+0\n       [2] [LF27T35] 1920x1080\t+3440+206\n")
    check("monitor list: two displays", listed.count == 2 && listed[0].id == 1 && listed[1].name == "LF27T35"
          && listed[1].x == 3440 && listed[1].y == 206 && listed[1].size == PixelSize(1920, 1080), "\(listed)")
    let left = parseMonitorList("  [3] [Built-in Retina Display] 1728x1117\t-1728+0")
    check("monitor list: negative origin and spaces in name", left.count == 1 && left[0].x == -1728
          && left[0].name == "Built-in Retina Display", "\(left)")
    check("monitor list: no displays", parseMonitorList("listing 0 monitors:\n").isEmpty)

    // Host status decoding.
    func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) -> T? { try? JSONDecoder().decode(T.self, from: Data(json.utf8)) }
    let base = #""hostname":"h","uptimeSeconds":90,"load":"0.1","remoteDesktopActive":true"#
    let headless: HostStatus? = decode("{\(base),\"shareMode\":\"extend\",\"monitors\":[],\"physicalConnected\":[],\"rdpClients\":0,\"locked\":null}")
    check("status: headless host has nothing to mirror", headless != nil && headless?.mirrorSource == nil)
    let virtualOnly: HostStatus? = decode("{\(base),\"shareMode\":\"extend\",\"monitors\":[{\"connector\":\"Meta-0\",\"name\":\"Virtual remote monitor\",\"width\":1280,\"height\":720,\"virtual\":true,\"primary\":true}],\"physicalConnected\":[],\"rdpClients\":1,\"locked\":false}")
    check("status: a virtual monitor is not a mirror source", virtualOnly?.mirrorSource == nil && virtualOnly?.rdpClients == 1)
    let mixed: HostStatus? = decode("{\(base),\"shareMode\":\"mirror-primary\",\"monitors\":[{\"connector\":\"DP-1\",\"name\":\"A\",\"width\":2560,\"height\":1440,\"virtual\":false,\"primary\":false},{\"connector\":\"HDMI-1\",\"name\":\"LF27T35\",\"width\":1920,\"height\":1080,\"virtual\":false,\"primary\":true},{\"connector\":\"Meta-0\",\"name\":\"V\",\"width\":1280,\"height\":720,\"virtual\":true,\"primary\":false}],\"physicalConnected\":[\"DP-1\",\"HDMI-A-1\"],\"rdpClients\":0,\"locked\":true}")
    check("status: mirror source is the primary physical monitor", mixed?.mirrorSource?.connector == "HDMI-1"
          && mixed?.physicalMonitors.count == 2)
    let rich: HostStatus? = decode("{\(base),\"shareMode\":\"extend\",\"monitors\":[],\"physicalConnected\":[],\"rdpClients\":0,\"locked\":null,\"listening\":[3390],\"polkitOpen\":false,\"sudoNeedsPassword\":false,\"keyrings\":[{\"path\":\"/a\",\"label\":\"Login\",\"locked\":false,\"items\":16},{\"path\":\"/b\",\"label\":\"Default Keyring\",\"locked\":true,\"items\":4}],\"metrics\":{\"cpuPercent\":12.5,\"gpu\":{\"name\":\"RTX 2060\",\"util\":3,\"memUsedMB\":891,\"memTotalMB\":6144,\"temp\":36,\"power\":null,\"fan\":null},\"disks\":[{\"mount\":\"/\",\"totalGB\":875,\"usedGB\":780}],\"services\":[{\"name\":\"comfyui\",\"active\":\"active\",\"sub\":\"running\"}]}}")
    check("status: listening ports are optional", rich?.listening == [3390] && headless?.listening == nil)
    check("status: metrics decode with missing pieces", rich?.metrics?.cpuPercent == 12.5 && rich?.metrics?.gpu?.power == nil
          && rich?.metrics?.memTotalMB == nil && rich?.metrics?.services?.first?.name == "comfyui")
    check("status: disk percentage", abs((rich?.metrics?.disks?.first?.percent ?? 0) - 89.14) < 0.01
          && DiskInfo(mount: "/x", totalGB: 0, usedGB: 0).percent == 0)
    let three = [DiskInfo(mount: "/", totalGB: 939, usedGB: 661), DiskInfo(mount: "/mnt/a", totalGB: 491, usedGB: 392),
                 DiskInfo(mount: "/mnt/b", totalGB: 100, usedGB: 1)]
    check("disks: default is root, a chosen mount wins, a vanished mount falls back", pickDisk(three, mount: "")?.mount == "/"
          && pickDisk(three, mount: "/mnt/b")?.mount == "/mnt/b" && pickDisk(three, mount: "/gone")?.mount == "/"
          && pickDisk(Array(three.dropFirst()), mount: "/gone")?.mount == "/mnt/a" && pickDisk([], mount: "/") == nil)
    check("disks: cycling wraps both ways", nextDisk(three, after: "/")?.mount == "/mnt/a"
          && nextDisk(three, after: "/mnt/b")?.mount == "/" && nextDisk(three, after: "/", step: -1)?.mount == "/mnt/b"
          && nextDisk(three, after: "/gone")?.mount == "/mnt/a" && nextDisk(three, after: nil)?.mount == "/mnt/a")
    check("disks: one disk cycles to itself, none to nothing", nextDisk([three[0]], after: "/")?.mount == "/"
          && nextDisk([], after: "/") == nil)
    check("status: only locked keyrings need unlocking", rich?.lockedKeyrings.map(\.label) == ["Default Keyring"]
          && headless?.lockedKeyrings.isEmpty == true)
    check("status: metrics are optional", headless?.metrics == nil)
    check("status: malformed payload is rejected", (decode("{}") as HostStatus?) == nil && (decode("not json") as HostStatus?) == nil)

    // Files.
    func listing(_ path: String, _ names: [(String, Bool)]) -> FileListing {
        FileListing(path: path, parent: "/", entries: names.map { FileEntry(name: $0.0, dir: $0.1, link: false, size: 1, mtime: 0) },
                    truncated: false, error: nil)
    }
    let listings = ["/home/a": listing("/home/a", [("docs", true), ("src", true), ("a.txt", false)]),
                    "/home/a/docs": listing("/home/a/docs", [("deep", true), ("b.md", false)]),
                    "/home/a/docs/deep": listing("/home/a/docs/deep", [("c", false)]),
                    "/home/a/src": listing("/home/a/src", [])]
    var rows = fileRows(root: "/home/a", listings: listings, expanded: [])
    check("tree: collapsed shows only the root folder", rows.map(\.path) == ["/home/a/docs", "/home/a/src", "/home/a/a.txt"])
    rows = fileRows(root: "/home/a", listings: listings, expanded: ["/home/a/docs", "/home/a/docs/deep", "/home/a/src"])
    check("tree: expanded folders nest in order with depth",
          rows.map(\.path) == ["/home/a/docs", "/home/a/docs/deep", "/home/a/docs/deep/c", "/home/a/docs/b.md", "/home/a/src", "/home/a/a.txt"]
          && rows.map(\.depth) == [0, 1, 2, 1, 0, 0])
    rows = fileRows(root: "/home/a", listings: listings, expanded: ["/home/a/docs/deep", "/home/a/missing"])
    check("tree: a child stays hidden while its parent is collapsed or not loaded", rows.count == 3)
    check("tree: unknown root is empty", fileRows(root: "/nope", listings: listings, expanded: []).isEmpty)
    check("tree: root slash joins without doubling", joinPath("/", "etc") == "/etc" && joinPath("/a", "b") == "/a/b")
    let denied: FileListing? = decode(#"{"path":"/root","parent":"/","entries":[],"truncated":false,"error":"Permission denied"}"#)
    check("listing: error and odd names decode", denied?.error == "Permission denied"
          && (decode(#"{"path":"/t","parent":"/","entries":[{"name":"it's \"x\" $(y) é","dir":false,"link":true,"size":0,"mtime":1}],"truncated":true}"#) as FileListing?)?.entries.first?.name == "it's \"x\" $(y) é")
    check("byte formatting", formatBytes(0) == "0 B" && formatBytes(1023) == "1023 B" && formatBytes(1536) == "1.5 KB"
          && formatBytes(250 * 1024 * 1024) == "250 MB" && formatBytes(-5) == "0 B")

    // Host actions.
    let sudoOK: SudoResult? = decode(#"{"ok":true,"auth":true,"code":0,"output":"0"}"#)
    let sudoDenied: SudoResult? = decode(#"{"ok":false,"auth":false}"#)
    check("sudo: success, refused password and failed command are told apart", sudoOK?.ok == true
          && sudoDenied?.auth == false && (decode(#"{"ok":false,"auth":true,"code":3,"output":"x"}"#) as SudoResult?)?.code == 3)
    let unlock: KeyringUnlock? = decode(#"{"ok":false,"auth":false,"results":[{"label":"Login","ok":true},{"label":"Default Keyring","ok":false}],"keyrings":[]}"#)
    check("keyring: partial unlock reports each keyring", unlock?.ok == false && unlock?.results.filter(\.ok).count == 1)
    check("admin actions: destructive ones ask first", AdminAction.presets.filter { $0.confirm != nil }.map(\.id) == ["apt-upgrade", "reboot", "poweroff"]
          && Set(AdminAction.presets.map(\.id)).count == AdminAction.presets.count)

    // Services, containers, processes.
    let unitsJSON = #"{"units":[{"scope":"user","name":"comfyui.service","description":"ComfyUI na GPU","active":"active","sub":"running","enabled":"enabled","custom":true,"result":"success","restarts":0,"activeSeconds":53041,"memoryMB":331.2,"pid":2808},{"scope":"user","name":"bd-sync.service","description":"mantem o bd","active":"inactive","sub":"dead","enabled":"static","custom":true,"timer":"bd-sync.timer","timerActive":true,"nextRun":"Thu 2026-10-08 23:00:00 -03"},{"scope":"user","name":"gvfs-daemon.service","description":"Virtual filesystem","active":"active","sub":"running","enabled":"static","custom":false},{"scope":"system","name":"apport-autoreport.service","description":"Process error reports","active":"failed","sub":"failed","enabled":"static","custom":false,"result":"exit-code"},{"scope":"user","name":"old.service","description":"","active":"inactive","sub":"dead","enabled":"disabled","custom":true}]}"#
    let units = (decode(unitsJSON) as UnitList?)?.units ?? []
    check("units: decode with optional fields", units.count == 5 && units[0].memoryMB == 331.2 && units[1].pid == nil
          && units[1].timer == "bd-sync.timer" && units[0].shortName == "comfyui")
    check("units: filters keep scopes apart", filterUnits(units, filter: .mine, search: "").map(\.shortName) == ["comfyui", "bd-sync", "old"]
          && filterUnits(units, filter: .user, search: "").count == 4 && filterUnits(units, filter: .system, search: "").map(\.name) == ["apport-autoreport.service"])
    check("units: search matches name and description, ignoring case", filterUnits(units, filter: .user, search: " GPU ").map(\.shortName) == ["comfyui"]
          && filterUnits(units, filter: .user, search: "SYNC").count == 1 && filterUnits(units, filter: .mine, search: "zzz").isEmpty
          && filterUnits([], filter: .mine, search: "").isEmpty)
    check("units: state wording tells a timer job from a stopped service", unitStateText(units[0]) == "em execução"
          && unitStateText(units[1]) == "aguardando o timer" && unitStateText(units[3]) == "falhou" && unitStateText(units[4]) == "parado")
    check("units: tone", unitTone(units[0]) == .good && unitTone(units[1]) == .idle && unitTone(units[3]) == .bad)
    check("units: boot toggle only where it applies", units[0].canToggleBoot && units[4].canToggleBoot && !units[1].canToggleBoot)
    check("units: names are validated before leaving the Mac", validUnitName("comfyui.service") && validUnitName("user@1000.service")
          && validUnitName("bd-sync.timer") && !validUnitName("a; rm -rf x.service") && !validUnitName("--help.service")
          && !validUnitName("comfyui") && !validUnitName("") && !validUnitName("a b.service") && !validUnitName("x.socket"))
    let boxes = (decode(#"{"available":true,"containers":[{"id":"b213","name":"web-1","image":"nginx","state":"running","status":"Up 15 hours","ports":"127.0.0.1:4300->80/tcp","project":"site"},{"id":"c1","name":"job","image":"busybox","state":"exited","status":"Exited (0) 2 hours ago","ports":"","project":""},{"id":"c2","name":"crash","image":"api","state":"exited","status":"Exited (137) 1 minute ago","ports":"","project":"site"}]}"#) as ContainerList?)?.containers ?? []
    check("containers: tone separates a clean exit from a crash", boxes.map(containerTone) == [.good, .idle, .bad]
          && boxes.map(\.isRunning) == [true, false, false])
    check("containers: search covers name, image and project", filterContainers(boxes, search: "SITE").count == 2
          && filterContainers(boxes, search: "busy").map(\.name) == ["job"] && filterContainers(boxes, search: "").count == 3)
    check("containers: docker missing is reported, not an empty list", (decode(#"{"available":false,"containers":[],"error":"permission denied"}"#) as ContainerList?)?.available == false)
    let procs = (decode(#"{"processes":[{"pid":4197,"name":"localsearch-3","cpu":98.4,"memMB":1380.5,"seconds":53035,"user":"ana","own":true,"command":"/usr/libexec/localsearch-3"},{"pid":3666,"name":"dockerd","cpu":1.9,"memMB":119.5,"seconds":10,"user":"root","own":false,"command":""}],"cores":12}"#) as ProcessList?)
    check("processes: decode, ownership decides who may be killed without sudo", procs?.processes.map(\.own) == [true, false] && procs?.cores == 12)
    check("actions: refused, failed and done are distinct", (decode(#"{"ok":false,"auth":false,"output":""}"#) as ActionResult?)?.auth == false
          && (decode(#"{"ok":false,"auth":true,"output":"Unit x not found."}"#) as ActionResult?)?.output == "Unit x not found."
          && (decode(#"{"ok":true,"auth":true}"#) as ActionResult?)?.ok == true)
    check("logs: container detail carries the stats when present", (decode(#"{"ok":true,"text":"a\nb","cpu":"0.00%","memory":"9MiB / 30GiB"}"#) as LogResult?)?.cpu == "0.00%"
          && (decode(#"{"ok":false,"text":"invalid request"}"#) as LogResult?)?.memory == nil)
    check("memory formatting", formatMemory(331.2) == "331 MB" && formatMemory(1380.5) == "1.3 GB" && formatMemory(0) == "0 MB")

    // Ports, Tailscale, Cloudflare, Docker details.
    let portList: PortList? = decode(#"{"ports":[{"proto":"tcp","port":22,"exposure":"public","addresses":["0.0.0.0","[::]"],"process":"sshd","pid":900,"unit":"ssh.service","container":"","ufwAllowed":false},{"proto":"tcp","port":4300,"exposure":"local","addresses":["127.0.0.1"],"process":"docker-proxy","pid":6850,"unit":"docker.service","container":"game-1","ufwAllowed":false},{"proto":"tcp","port":8443,"exposure":"tailnet","addresses":["100.64.0.7"],"process":"tailscaled","pid":1,"unit":"tailscaled.service","container":""},{"proto":"udp","port":5353,"exposure":"public","addresses":["0.0.0.0"],"process":"","pid":0,"unit":"","container":""}],"firewall":{"state":"active","allowed":[445],"rules":["445/tcp ALLOW Anywhere"]}}"#)
    let ports = portList?.ports ?? []
    check("ports: owner prefers container, then unit, then process", ports.map(\.owner) == ["ssh", "game-1", "tailscaled", "desconhecido"])
    check("ports: scopes and UDP switch", filterPorts(ports, scope: .all, search: "", udp: false).count == 3
          && filterPorts(ports, scope: .all, search: "", udp: true).count == 4
          && filterPorts(ports, scope: .lan, search: "", udp: false).map(\.port) == [22]
          && filterPorts(ports, scope: .local, search: "", udp: false).map(\.port) == [4300]
          && filterPorts(ports, scope: .tailnet, search: "", udp: true).map(\.port) == [8443])
    check("ports: search by number, owner and process", filterPorts(ports, scope: .all, search: "430", udp: false).map(\.port) == [4300]
          && filterPorts(ports, scope: .all, search: "GAME", udp: false).count == 1
          && filterPorts(ports, scope: .all, search: "sshd", udp: false).count == 1 && filterPorts(ports, scope: .all, search: "zz", udp: true).isEmpty)
    check("ports: address a browser can use", portURL(ports[0], environment: env, tunnelPort: nil)?.absoluteString == "http://192.0.2.10:22"
          && portURL(ports[2], environment: env, tunnelPort: nil)?.absoluteString == "https://lab.example.ts.net:8443"
          && portURL(ports[1], environment: env, tunnelPort: nil) == nil
          && portURL(ports[1], environment: env, tunnelPort: 24300)?.absoluteString == "http://localhost:24300"
          && portURL(ports[3], environment: env, tunnelPort: nil) == nil
          && portURL(ports[0], environment: other, tunnelPort: nil)?.host == "192.0.2.10")
    check("firewall: state and allowed ports decode", portList?.firewall.state == "active" && portList?.firewall.allowed == [445])
    let ts: TailscaleInfo? = decode(#"{"installed":true,"version":"1.104.1","state":"Running","name":"box.tail.ts.net","ips":["100.1.1.1"],"serve":[{"port":443,"path":"/","funnel":false,"target":"http://127.0.0.1:3774","url":"https://box.tail.ts.net/"},{"port":8443,"path":"/","funnel":true,"target":"http://127.0.0.1:3101","url":"https://box.tail.ts.net:8443/"}],"peers":[{"name":"mac","ip":"100.2.2.2","os":"macOS","online":true}]}"#)
    check("tailscale: status, serve and funnel decode", ts?.running == true && ts?.serve.filter(\.funnel).map(\.port) == [8443] && ts?.peers.first?.online == true)
    check("tailscale: absent or stopped", (decode(#"{"installed":false,"serve":[],"peers":[]}"#) as TailscaleInfo?)?.running == false
          && (decode(#"{"installed":true,"state":"NeedsLogin","serve":[],"peers":[]}"#) as TailscaleInfo?)?.running == false)
    check("tailscale: serve target must be local", validServeTarget("3000") && validServeTarget("http://127.0.0.1:3000") && validServeTarget("https://localhost:8443/app")
          && !validServeTarget("http://evil.example.com") && !validServeTarget("0") && !validServeTarget("70000") && !validServeTarget("")
          && !validServeTarget("ftp://127.0.0.1") && !validServeTarget("http://10.0.0.5:80"))
    let cfInfo: CloudflareInfo? = decode(#"{"installed":true,"version":"2026.10.0","service":"inactive","serviceInstalled":false,"loggedIn":true,"tunnels":[{"id":"a","name":"homelab","created":"2026-08-19","connections":4}],"quick":[{"port":18459,"url":"https://x.trycloudflare.com"}]}"#)
    check("cloudflare: tunnels and quick tunnels decode", cfInfo?.tunnels.first?.connections == 4 && cfInfo?.quick.first?.port == 18459
          && (decode(#"{"installed":false,"tunnels":[],"quick":[]}"#) as CloudflareInfo?)?.installed == false)
    check("cloudflare: hostnames", validHostname("app.example.dev") && validHostname("a-b.example.com") && !validHostname("localhost")
          && !validHostname("not a host") && !validHostname("a..b.com") && !validHostname(".com") && !validHostname("x.c") && !validHostname("é.com"))
    check("actions: an address to open rides along", (decode(#"{"ok":true,"auth":true,"output":"","url":"https://login.tailscale.com/a/1"}"#) as ActionResult?)?.url == "https://login.tailscale.com/a/1")
    let detail: ContainerDetail? = decode(#"{"ok":true,"image":"api","restart":"unless-stopped","env":[{"key":"AWS_SECRET_ACCESS_KEY","value":"••••••"},{"key":"PORT","value":"3000"}],"mounts":["/a → /b"],"composeFiles":["/x/compose.yml"],"project":"cannexo-dev"}"#)
    check("docker: details decode; secret values arrive masked", detail?.env?.first?.value == "••••••" && detail?.composeFiles?.count == 1
          && (decode(#"{"ok":false,"error":"No such object"}"#) as ContainerDetail?)?.error != nil)
    check("files: content, refusal and missing permission decode", (decode(#"{"ok":true,"auth":true,"path":"/a","content":"x\n","writable":false,"backup":true}"#) as FileContent?)?.backup == true
          && (decode(#"{"ok":false,"path":"/usr/bin/true","error":"arquivo binário"}"#) as FileContent?)?.content == nil
          && (decode(#"{"ok":false,"auth":false,"path":"/etc/shadow","error":"sem permissão de leitura"}"#) as FileContent?)?.auth == false)
    check("units: file path is optional", units[0].file == nil
          && (decode(#"{"scope":"user","name":"a.service","description":"","active":"active","sub":"running","enabled":"enabled","custom":true,"file":"/home/a/.config/systemd/user/a.service"}"#) as UnitInfo?)?.file != nil)

    // Updates.
    check("versions: numeric comparison, not text", isNewer("5.10.0", than: "5.9.3") && isNewer("v5.1", than: "5.0.9")
          && isNewer("6", than: "5.99.99") && !isNewer("5.0", than: "5.0.0") && !isNewer("5.0.0", than: "5.0")
          && !isNewer("4.9.9", than: "5.0") && isNewer("5.0.1", than: "5.0"))
    check("versions: junk never counts as newer", !isNewer("", than: "5.0") && !isNewer("latest", than: "5.0")
          && isNewer("5.1.0-beta", than: "5.0.0") && versionNumbers("v5.2.1+build7") == [5, 2, 1] && versionNumbers("x") == [])
    let release: ReleaseInfo? = decode(#"{"tag_name":"v5.1.0","name":"Home Lab 5.1.0","body":"notas","html_url":"https://github.com/o/r/releases/tag/v5.1.0","draft":false,"prerelease":false,"assets":[{"name":"Home-Lab-5.1.0.dmg","browser_download_url":"https://e/x.dmg","size":9},{"name":"Home-Lab-5.1.0.app.zip","browser_download_url":"https://e/x.zip","digest":"sha256:abc","size":8},{"name":"homelab-host_1.3_all.deb","browser_download_url":"https://e/x.deb"}]}"#)
    check("release: the updater takes the zipped app, not the DMG or the .deb", release?.appArchive?.name == "Home-Lab-5.1.0.app.zip"
          && release?.appArchive?.digest == "sha256:abc" && release?.version == "5.1.0")
    check("release: offered only when newer", updateOffer(release, running: "5.0.0")?.version == "5.1.0"
          && updateOffer(release, running: "5.1.0") == nil && updateOffer(release, running: "5.2") == nil && updateOffer(nil, running: "1") == nil)
    var draft = release
    draft?.draft = true
    var beta = release
    beta?.prerelease = true
    var appless = release
    appless?.assets.removeAll { $0.name.hasSuffix(".zip") }
    check("release: drafts, pre-releases and releases without the app are not offered", updateOffer(draft, running: "5.0") == nil
          && updateOffer(beta, running: "5.0") == nil && updateOffer(appless, running: "5.0") == nil)
    check("release: a repository with no release yet decodes as nothing", (decode(#"{"message":"Not Found"}"#) as ReleaseInfo?) == nil)

    // System controls.
    let sys: SystemInfo? = decode(#"{"rebootRequired":false,"updates":12,"securityUpdates":6,"powerProfile":"balanced","powerProfiles":["performance","balanced","power-saver"],"cacheMB":11609.1,"failedUser":0,"failedSystem":1,"sessions":3}"#)
    check("system: updates wording", sys?.updatesText == "12 pendentes · 6 de segurança" && sys?.failedUnits == 1
          && (decode(#"{"rebootRequired":true,"updates":1,"securityUpdates":0}"#) as SystemInfo?)?.updatesText == "1 pendente"
          && (decode(#"{"rebootRequired":false,"updates":0}"#) as SystemInfo?)?.updatesText == "em dia")
    check("system: a host without apt-check or power profiles still decodes", (decode(#"{"rebootRequired":false}"#) as SystemInfo?)?.updatesText == "desconhecido"
          && (decode(#"{"rebootRequired":false}"#) as SystemInfo?)?.powerProfiles == nil && (decode(#"{"rebootRequired":false}"#) as SystemInfo?)?.failedUnits == 0)
    check("system: power profile names", powerProfileTitle("performance") == "Desempenho" && powerProfileTitle("power-saver") == "Economia"
          && powerProfileTitle("custom") == "custom")

    // Setup wizard.
    let ready: DetectInfo? = decode(#"{"user":"ana","hostname":"box","osName":"Ubuntu 26.04","desktop":"GNOME Shell 50.1","graphicalSession":true,"hasGrd":true,"hasOpenssl":true,"hasApt":true,"hasGi":true,"lanIP":"192.168.1.9","tailscaleName":"box.tail.ts.net","sudoNeedsPassword":false,"rdp":{"enabled":true,"port":3390,"fingerprint":"aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44ee55ff66aa11bb22cc33dd44","hasCredentials":true},"loginRdp":{"enabled":true,"port":3389,"fingerprint":"0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0","hasCredentials":true},"smbShares":["home"]}"#)
    check("detect: a prepared host needs nothing", ready?.supported == true && ready?.needsPackages == false
          && ready?.needsSetup == false && ready?.missing.isEmpty == true)
    let bare: DetectInfo? = decode(#"{"user":"u","hostname":"new","desktop":"GNOME Shell 49","hasGrd":false,"hasOpenssl":true,"hasGi":true,"lanIP":"10.0.0.5","sudoNeedsPassword":true}"#)
    check("detect: a fresh host needs the package and the setup", bare?.needsPackages == true && bare?.needsSetup == true
          && bare?.missing == ["pacote gnome-remote-desktop"])
    let noGnome: DetectInfo? = decode(#"{"user":"u","hostname":"srv","desktop":""}"#)
    check("detect: a host without GNOME is not supported", noGnome?.supported == false && noGnome?.missing.count == 4)
    let built = ready.flatMap { makeEnvironment(name: "Estúdio", sshTarget: "ana@box", detect: $0, rdp: $0.rdp!, taken: ["estudio"]) }
    check("wizard: environment prefers the tailnet name and keeps both doors", built?.rdpHost == "box.tail.ts.net"
          && built?.id == "estudio-2" && built?.sessionPort == 3390 && built?.loginPort == 3389
          && built?.smbURL == "smb://192.168.1.9/home" && built?.tailscaleName == "box" && built?.sshTargets == ["ana@box"])
    let lanOnly = bare.flatMap { makeEnvironment(name: "Novo", sshTarget: "u@10.0.0.5", detect: $0,
                                                 rdp: RDPStatus(enabled: true, port: 3390, fingerprint: pin, hasCredentials: true), taken: []) }
    check("wizard: without tailnet it falls back to the LAN address and no remote login", lanOnly?.rdpHost == "10.0.0.5"
          && lanOnly?.loginPort == nil && lanOnly?.targets == [.session] && lanOnly?.smbURL == nil)
    check("wizard: no fingerprint, no environment", bare.flatMap { makeEnvironment(name: "x", sshTarget: "u@h", detect: $0,
              rdp: RDPStatus(enabled: true, port: 3390, fingerprint: nil, hasCredentials: true), taken: []) } == nil
          && bare.flatMap { makeEnvironment(name: "x", sshTarget: "u@h", detect: $0,
              rdp: RDPStatus(enabled: true, port: 3390, fingerprint: "zz", hasCredentials: true), taken: []) } == nil)
    let failedSetup: SetupResult? = decode(#"{"ok":false,"steps":[{"name":"certificate","ok":true,"detail":"kept"},{"name":"credentials","ok":false,"detail":"missing"}]}"#)
    check("setup: reports the step that failed", failedSetup?.steps?.first { !$0.ok }?.name == "credentials")
    check("setup: a crash in the host script still decodes", (decode(#"{"ok":false,"error":"KeyError: x"}"#) as SetupResult?)?.error != nil)

    let direct = parseTailscalePing("pong from lab (100.64.0.7) via 192.0.2.10:41641 in 2ms")
    check("tailscale ping: direct path", direct == TailscaleLink(direct: true, via: "192.0.2.10:41641", milliseconds: 2))
    let relay = parseTailscalePing("pong from lab (100.64.0.7) via DERP(gru) in 48ms")
    check("tailscale ping: relayed path", relay?.direct == false && relay?.milliseconds == 48)
    check("tailscale ping: timeout or junk", parseTailscalePing("ping \"x\" timed out") == nil && parseTailscalePing("") == nil)
    check("rate formatting", formatRate(0) == "0 KB/s" && formatRate(512) == "512 KB/s" && formatRate(2048) == "2.0 MB/s"
          && formatRate(-3) == "0 KB/s")
    check("uptime formatting", formatUptime(59) == "0min" && formatUptime(3700) == "1h 1min" && formatUptime(200000) == "2d 7h")

    // Memória and Hardware
    let meminfo = ["MemTotal": 32_000_000, "MemFree": 4_000_000, "MemAvailable": 12_000_000, "Buffers": 500_000,
                   "Cached": 9_000_000, "SReclaimable": 1_000_000, "Shmem": 1_500_000, "SUnreclaim": 400_000,
                   "KernelStack": 50_000, "PageTables": 150_000]
    let slices = memoryBreakdown(meminfo)
    let sliceTotal = slices.map(\.megabytes).reduce(0, +)
    check("memory: the parts add up to MemTotal", abs(sliceTotal - 32_000_000 / 1024.0) < 0.01, "\(sliceTotal)")
    check("memory: shared memory is taken out of the cache once",
          slices.first { $0.kind == .cache }.map { abs($0.megabytes - 8_500_000 / 1024.0) < 0.01 } == true
          && slices.first { $0.kind == .shared }.map { abs($0.megabytes - 1_500_000 / 1024.0) < 0.01 } == true)
    check("memory: apps are what is left", slices.first { $0.kind == .apps }.map { abs($0.megabytes - 16_900_000 / 1024.0) < 0.01 } == true)
    check("memory: counters that overshoot never go negative",
          memoryBreakdown(["MemTotal": 1000, "MemFree": 900, "Cached": 900]).allSatisfy { $0.megabytes >= 0 }
          && memoryBreakdown([:]).isEmpty)
    let before = MemorySnapshot(meminfo: [:], time: 100, vmstat: ["pgmajfault": 10, "pswpin": 0, "pswpout": 5])
    let after = MemorySnapshot(meminfo: [:], time: 104, vmstat: ["pgmajfault": 50, "pswpin": 8, "pswpout": 5])
    check("memory: rates per second", memoryRates(from: before, to: after) == MemoryRates(majorFaults: 10, swapIn: 2, swapOut: 0)
          && memoryRates(from: nil, to: after) == nil && memoryRates(from: after, to: before) == nil)
    let hardwareJSON = #"{"root":true,"sections":[{"id":"cpu","title":"Processador","icon":"cpu","summary":"6 núcleos","groups":[{"title":"Ryzen","rows":[["Núcleos","6"],["Threads","12"]],"badges":["AVX2"]}]}],"dimms":[{"locator":"DIMM 1","bank":"P0 CHANNEL A","installed":true,"sizeMB":16384,"type":"DDR4","configuredSpeed":"2133 MT/s","partNumber":"CMW32GX4M2D3600C18","ratedSpeed":3600},{"locator":"DIMM 0","bank":"P0 CHANNEL A","installed":false,"sizeMB":0,"type":""},{"locator":"DIMM 1","bank":"P0 CHANNEL B","installed":true,"sizeMB":16384,"type":"DDR4","configuredSpeed":"2133 MT/s","ratedSpeed":3600}]}"#
    let hardware: HardwareReport? = decode(hardwareJSON)
    check("hardware: report decodes rows sent as pairs", hardware?.sections.first?.groups.first?.rows.last == HardwareRow("Threads", "12"))
    let dimms = hardware?.dimms ?? []
    check("hardware: channel and title of a slot", dimms.first?.channel == "A" && dimms.first?.title == "P0 CHANNEL A · DIMM 1"
          && dimms.first?.sizeText == "16 GB" && dimms.first?.configuredMTs == 2133)
    check("hardware: dual channel when both channels are populated", memoryChannelMode(dimms) == "dual channel"
          && memoryChannelMode(Array(dimms.prefix(2))) == "canal único" && memoryChannelMode([]) == nil)
    check("hardware: advises XMP when modules run below their rating", memorySpeedAdvice(dimms)?.contains("3600") == true
          && memorySpeedAdvice(dimms.map { var m = $0; m.ratedSpeed = 2133; return m }) == nil)
    check("hardware: an empty slot lists no details", dimms[1].rows == [HardwareRow("Estado", "vazio")])
    if let hardware {
        let text = hardwareText(hardware, host: "lab", format: .text)
        let markdown = hardwareText(hardware, host: "lab", format: .markdown)
        let json = hardwareText(hardware, host: "lab", format: .json)
        check("hardware: text export", text.contains("== PROCESSADOR ==") && text.contains("Núcleos: 6") && text.contains("Recursos: AVX2"))
        check("hardware: markdown export", markdown.contains("## Processador") && markdown.contains("| Threads | 12 |"))
        check("hardware: JSON export decodes back", (try? JSONDecoder().decode(HardwareReport.self, from: Data(json.utf8))) == hardware)
    }

    // Memory explorer and upgrades
    check("explorer: int32 is little-endian", encodeMemValue("1000", as: .int32) == [0xE8, 0x03, 0, 0]
          && encodeMemValue("-1", as: .int32) == [0xFF, 0xFF, 0xFF, 0xFF] && encodeMemValue("4294967295", as: .int32) == [0xFF, 0xFF, 0xFF, 0xFF])
    check("explorer: out of range and junk are refused", encodeMemValue("300", as: .int8) == nil && encodeMemValue("abc", as: .int64) == nil
          && encodeMemValue("", as: .text) == nil && encodeMemValue("abc", as: .hex) == nil)
    check("explorer: float, double, text and hex", encodeMemValue("1,5", as: .float) == [0, 0, 0xC0, 0x3F]
          && encodeMemValue("1", as: .double) == [0, 0, 0, 0, 0, 0, 0xF0, 0x3F]
          && encodeMemValue("Hi", as: .text) == [0x48, 0x69] && encodeMemValue("de ad 0xBEEF", as: .hex) == [0xDE, 0xAD, 0xBE, 0xEF])
    let described = describeMemBytes([0xE8, 0x03, 0, 0, 0, 0, 0, 0])
    check("explorer: bytes read back as each type", described.contains(HardwareRow("Int32", "1000"))
          && described.contains(HardwareRow("Int64", "1000")) && described.contains(HardwareRow("Ponteiro", "0x3e8"))
          && describeMemBytes([]).count == 1)
    let region = MemRegion(start: "7f0000001000", end: "7f0000003000", perms: "rw-p", offset: "0", path: "")
    check("explorer: region bounds and kind", region.size == 0x2000 && region.writable && region.anonymous
          && region.contains(0x7f0000001000) && !region.contains(0x7f0000003000) && region.title == "anônima")
    check("hardware: kit text", MemoryKit(totalGB: 32, ddr: 4, modules: 2, speed: 3600, cl: 18).text == "2×16 GB DDR4-3600 CL18")
    let upgradeJSON = #"{"id":"memory","title":"Memória","icon":"memorychip","current":[["Kit","2×16 GB"]],"facts":[["Slots","2 de 4"]],"advice":[{"level":"good","text":"Compre outro kit"}],"shopping":[{"title":"Kit","query":"CMW32GX4M2D3600C18"}]}"#
    let card: UpgradeCard? = decode(upgradeJSON)
    check("upgrades: card decodes and exports", card.map { upgradeText([$0], host: "lab").contains("+ Compre outro kit") } == true
          && card?.current.first == HardwareRow("Kit", "2×16 GB"))
    check("upgrades: shopping links", ShoppingSite.mercadoLivre.url("kit memoria 2x32GB")?.absoluteString == "https://lista.mercadolivre.com.br/kit-memoria-2x32GB"
          && ShoppingSite.google.url("RTX 4070")?.absoluteString.contains("q=RTX%204070") == true
          && ShoppingSite.kabum.url("SSD NVMe 2TB")?.absoluteString == "https://www.kabum.com.br/busca/SSD-NVMe-2TB")

    // Local Mac environment support.
    let localMac = HostEnvironment.localMac(name: "Mac mini (Este Mac)")
    check("local mac: defaults and platform properties",
          localMac.id == HostEnvironment.localMacID && localMac.isLocalMac && localMac.isMac
          && localMac.effectivePlatform == .macos && localMac.rdpHost == "localhost"
          && localMac.sessionPort == 5900 && localMac.sshTargets.isEmpty)
    check("linux env: defaults to linux platform and non-local when optional fields omitted",
          env.effectivePlatform == .linux && !env.isMac && !env.isLocalMac)
    let legacyJSON = #"{"id":"legacy-1","name":"Lab","rdpHost":"lab.ts.net","sshTargets":["lab"],"sessionPort":3390,"sessionFingerprint":"aa"}"#
    let decodedLegacy: HostEnvironment? = decode(legacyJSON)
    check("legacy environments.json decodes without platform/isLocal",
          decodedLegacy?.id == "legacy-1" && decodedLegacy?.effectivePlatform == .linux && decodedLegacy?.isLocalMac == false)
    let encodedMac = try? JSONEncoder().encode(localMac)
    check("local mac environment round-trips through JSON",
          encodedMac.flatMap { try? JSONDecoder().decode(HostEnvironment.self, from: $0) } == localMac)
    check("mac admin presets: destructive ones ask first and ids are unique",
          AdminAction.macPresets.filter { $0.confirm != nil }.map(\.id) == ["reboot", "poweroff"]
          && Set(AdminAction.macPresets.map(\.id)).count == AdminAction.macPresets.count)
    check("units: macOS launchd labels and plist names are accepted",
          validUnitName("com.apple.screensharing") && validUnitName("homebrew.mxcl.postgresql")
          && validUnitName("com.homelab.agent.plist") && validUnitName("org.nixos.nix-daemon")
          && !validUnitName(".hidden.plist") && !validUnitName("com..bad") && !validUnitName("bad."))
        check("ports: local mac opens all TCP exposures directly on localhost without tunnel",
              portURL(ports[0], environment: localMac, tunnelPort: nil)?.absoluteString == "http://localhost:22"
              && portURL(ports[1], environment: localMac, tunnelPort: nil)?.absoluteString == "http://localhost:4300"
              && portURL(ports[2], environment: localMac, tunnelPort: nil)?.absoluteString == "https://localhost:8443"
              && portURL(ports[3], environment: localMac, tunnelPort: nil) == nil)

        // Maintenance & Packages.
        let pkgJSON = #"{"managers":[{"id":"brew","name":"Homebrew","icon":"mug.fill","version":"4.4.10","installedCount":2,"outdatedCount":1,"canInstall":true,"canCleanup":true,"items":[{"name":"ripgrep","version":"14.1.0","latest":"14.1.1","outdated":true,"kind":"formula","manager":"brew","description":"Fast search tool"},{"name":"orbstack","version":"1.9.0","outdated":false,"kind":"cask","manager":"brew"}]},{"id":"mise","name":"mise","icon":"wrench.and.screwdriver.fill","installedCount":1,"outdatedCount":0,"canCleanup":true,"items":[{"name":"node","version":"22.11.0","outdated":false,"manager":"mise"}]}]}"#
        let pkgReport: PackageReport? = decode(pkgJSON)
        check("packages: report decodes managers and items",
              pkgReport?.managers.count == 2 && pkgReport?.totalInstalled == 3 && pkgReport?.totalOutdated == 1
              && pkgReport?.managers.first?.items.first?.latest == "14.1.1"
              && pkgReport?.managers.last?.canInstall == nil)
        let brewItems = pkgReport?.managers.first?.items ?? []
        check("packages: filter by outdated and search",
              filterPackages(brewItems, outdatedOnly: true, search: "").map(\.name) == ["ripgrep"]
              && filterPackages(brewItems, outdatedOnly: false, search: "cask").map(\.name) == ["orbstack"]
              && filterPackages(brewItems, outdatedOnly: false, search: "FAST").map(\.name) == ["ripgrep"]
              && filterPackages(brewItems, outdatedOnly: true, search: "orb").isEmpty)
        check("packages: name validation accepts scoped and versioned packages, rejects flags and shell chars",
              validPackageName("ripgrep") && validPackageName("@anthropic-ai/claude-code") && validPackageName("node@22")
              && validPackageName("aqua:cli/cli") && !validPackageName("") && !validPackageName("--force")
              && !validPackageName("foo;rm -rf /") && !validPackageName("a b") && !validPackageName("../etc"))
        let scanJSON = #"{"totalReclaimableMB":3480.5,"scannedAt":1763740000,"categories":[{"id":"brew-cache","title":"Cache do Homebrew","subtitle":"Arquivos baixados antigos","icon":"mug.fill","sizeMB":1536.0,"itemCount":42,"safe":true,"path":"/Users/demo/Library/Caches/Homebrew","detail":"Downloads antigos"},{"id":"docker","title":"Cache do Docker","subtitle":"Imagens órfãs e cache de build","icon":"shippingbox.fill","sizeMB":1944.5,"safe":false}],"maintenance":[{"id":"flush-dns","title":"Limpar cache DNS","subtitle":"Recarrega mDNSResponder","icon":"network","needsSudo":true},{"id":"brew-cleanup","title":"Homebrew Cleanup","subtitle":"Remove versões antigas","icon":"mug.fill"}],"topFolders":[{"name":"Caches","path":"/Users/demo/Library/Caches","sizeMB":4200.0},{"name":"Downloads","path":"/Users/demo/Downloads","sizeMB":2100.0}]}"#
        let scan: CleanupScan? = decode(scanJSON)
        check("cleanup scan: decodes categories, tasks and top folders",
              scan?.categories.count == 2 && scan?.categories.filter(\.safe).map(\.id) == ["brew-cache"]
              && scan?.categories.first?.itemCount == 42 && scan?.categories.last?.path == nil
              && scan?.maintenance.count == 2 && scan?.maintenance.first?.needsSudo == true
              && scan?.topFolders?.first?.name == "Caches")
        let minimalScan: CleanupScan? = decode(#"{"totalReclaimableMB":0,"categories":[],"maintenance":[]}"#)
        check("cleanup scan: optional fields can be omitted",
              minimalScan?.scannedAt == nil && minimalScan?.topFolders == nil && minimalScan?.totalReclaimableMB == 0)
        let cleanOK: CleanupResult? = decode(#"{"ok":true,"auth":true,"freedMB":1536.0,"output":"Removed 42 files"}"#)
        let cleanAuth: CleanupResult? = decode(#"{"ok":false,"auth":false}"#)
        check("cleanup run: decodes success, freed size and auth refusal",
              cleanOK?.ok == true && cleanOK?.freedMB == 1536.0 && cleanOK?.output == "Removed 42 files"
              && cleanAuth?.ok == false && cleanAuth?.auth == false && cleanAuth?.freedMB == nil)

        // AI Agents.
        let agentsJSON = ##"{"defaultCwd":"/Users/demo/Developer","agents":[{"id":"claude","name":"Claude Code","kind":"cli","installed":true,"version":"1.0.42","path":"/opt/homebrew/bin/claude","manager":"npm","running":true,"canRunPrompt":true,"canUpdate":true,"canInstall":false,"canLaunch":true,"updateHint":"npm i -g @anthropic-ai/claude-code","icon":"sparkles","accent":"amber"},{"id":"codex","name":"Codex CLI","kind":"cli","installed":false,"manager":"npm","canRunPrompt":false,"canUpdate":false,"canInstall":true,"canLaunch":false,"installHint":"npm i -g @openai/codex","accent":"#38BDF8"},{"id":"app-t3","name":"T3 Code","kind":"app","installed":true,"version":"0.9.1","path":"/Applications/T3 Code.app","running":true,"canLaunch":true}]}"##
        let agentReport: AIAgentReport? = decode(agentsJSON)
        check("ai agents: report decodes full and optional fields",
              agentReport?.defaultCwd == "/Users/demo/Developer" && agentReport?.agents.count == 3
              && agentReport?.agents.first?.version == "1.0.42"
              && agentReport?.agents.first?.canRunPrompt == true
              && agentReport?.agents[1].installed == false && agentReport?.agents[1].canInstall == true
              && agentReport?.agents[1].installHint == "npm i -g @openai/codex"
              && agentReport?.agents.last?.manager == nil && agentReport?.agents.last?.canLaunch == true)
        let minimalAgentReport: AIAgentReport? = decode(#"{"agents":[]}"#)
        check("ai agents: empty report decodes without defaultCwd",
              minimalAgentReport?.agents.isEmpty == true && minimalAgentReport?.defaultCwd == nil)
        let agentList = agentReport?.agents ?? []
        check("ai agents: filter by installed and search",
              filterAIAgents(agentList, installedOnly: false).count == 3
              && filterAIAgents(agentList, installedOnly: true).map(\.id) == ["claude", "app-t3"]
              && filterAIAgents(agentList, installedOnly: false, search: "codex").map(\.id) == ["codex"]
              && filterAIAgents(agentList, installedOnly: true, search: "codex").isEmpty
              && filterAIAgents(agentList, installedOnly: false, search: "NPM").count == 2)
        let agentActionOK: AIAgentActionResult? = decode(#"{"ok":true,"output":"Hello from Claude","version":"1.0.43","durationMs":1420}"#)
        let agentActionErr: AIAgentActionResult? = decode(#"{"ok":false,"error":"command timed out","durationMs":120000}"#)
        let agentActionMin: AIAgentActionResult? = decode(#"{"ok":true}"#)
        check("ai agent action: decodes success, error and minimal payloads",
              agentActionOK?.ok == true && agentActionOK?.output == "Hello from Claude"
              && agentActionOK?.version == "1.0.43" && agentActionOK?.durationMs == 1420 && agentActionOK?.error == nil
              && agentActionErr?.ok == false && agentActionErr?.error == "command timed out" && agentActionErr?.durationMs == 120000
              && agentActionMin?.ok == true && agentActionMin?.output == nil)
        check("ai agent duration formatting",
              formatDurationMs(420) == "420 ms" && formatDurationMs(1450) == "1.5s" && formatDurationMs(125_000) == "2m 5s")

        // Análise Profunda (agent ≥ 2.1 contract, API-DEEP-ANALYSIS.md).
        let volumesResp: DiskVolumesResponse? = decode(#"{ "ok": true, "home": "/Users/demo", "volumes": [ { "mount": "/", "fs": "apfs", "totalBytes": 494000000000, "usedBytes": 466000000000, "freeBytes": 28000000000 } ], "suggestedRoots": [ {"path": "/Users/demo", "label": "Pasta pessoal"}, {"path": "/", "label": "Disco inteiro"} ] }"#)
        check("deep: volumes decode with suggested roots",
              volumesResp?.home == "/Users/demo" && volumesResp?.volumes.first?.totalBytes == 494_000_000_000
              && abs((volumesResp?.volumes.first?.usedFraction ?? 0) - 0.9433) < 0.001
              && volumesResp?.suggestedRoots?.map(\.label) == ["Pasta pessoal", "Disco inteiro"])
        let scanning: DiskScanStatus? = decode(#"{ "ok": true, "root": "/Users/demo", "status": "scanning", "progress": { "files": 120345, "dirs": 8812, "bytes": 51234567890, "errors": 3, "elapsedMs": 4120 }, "finishedAt": null, "error": null }"#)
        let scanDone: DiskScanStatus? = decode(#"{"ok":true,"root":"/","status":"done","progress":{"files":1,"dirs":1,"bytes":1,"elapsedMs":9},"finishedAt":1795290348}"#)
        check("deep: scan status decodes progress, done and nulls",
              scanning?.isScanning == true && scanning?.progress?.files == 120345 && scanning?.progress?.bytes == 51_234_567_890
              && scanning?.progress?.errors == 3 && scanning?.finishedAt == nil && scanning?.error == nil
              && scanDone?.isDone == true && scanDone?.finishedAt == 1795290348 && scanDone?.progress?.errors == nil)
        let tree: DiskTreeResponse? = decode(#"{ "ok": true, "root": "/Users/demo", "path": "/Users/demo/Library", "parent": "/Users/demo", "sizeBytes": 30123456789, "files": 210000, "dirs": 15000, "modified": 1795290000, "children": [ { "name": "Caches", "path": "/Users/demo/Library/Caches", "kind": "dir", "sizeBytes": 5000000000, "files": 40000, "dirs": 900, "modified": 1795280000, "share": 0.166 }, { "name": "big.iso", "path": "/Users/demo/Library/big.iso", "kind": "file", "sizeBytes": 2000000000, "files": 1, "dirs": 0, "modified": 1790000000, "share": 0.066 }, { "name": "(312 arquivos menores)", "path": null, "kind": "other", "sizeBytes": 12000000, "files": 312, "dirs": 0, "modified": null, "share": 0.0004 } ] }"#)
        check("deep: tree decodes dirs, files and the folded 'other' row",
              tree?.parent == "/Users/demo" && tree?.children.count == 3 && tree?.children[0].isDir == true
              && tree?.children[1].kind == "file" && tree?.children[2].isOther == true && tree?.children[2].path == nil
              && tree?.children[2].id == "other:(312 arquivos menores)" && tree?.children[0].share == 0.166)
        let large: DiskFilesResponse? = decode(#"{ "ok": true, "files": [ { "path": "/a/x.iso", "name": "x.iso", "sizeBytes": 1, "modified": 1, "accessed": 1, "ext": "iso" } ] }"#)
        check("deep: large/old file rows decode", large?.files.first?.ext == "iso" && large?.files.first?.accessed == 1)
        let dupsResp: DiskDuplicatesResponse? = decode(#"{ "ok": true, "wastedBytes": 123, "hashedFiles": 812, "elapsedMs": 2300, "groups": [ { "hash": "b3:aa", "sizeBytes": 50000000, "count": 3, "wastedBytes": 100000000, "files": [ { "path": "/a/1", "modified": 10 }, { "path": "/a/2", "modified": 30 }, { "path": "/a/3", "modified": 20 } ] }, { "hash": "b3:bb", "sizeBytes": 5, "count": 2, "wastedBytes": 5, "verified": true, "files": [ { "path": "/b/1", "modified": 7 }, { "path": "/b/2", "modified": 7 } ] }, { "hash": "b3:cc", "sizeBytes": 2000000000, "count": 2, "wastedBytes": 2000000000, "verified": false, "files": [ { "path": "/c/1", "modified": 1 }, { "path": "/c/2", "modified": 2 } ] } ] }"#)
        let dupSel = duplicateDefaultSelection(dupsResp?.groups ?? [])
        check("deep: duplicates decode; default selection keeps the newest copy and skips sampled groups",
              dupsResp?.hashedFiles == 812 && dupsResp?.groups.count == 3
              && dupsResp?.groups[0].isVerified == true && dupsResp?.groups[1].verified == true
              && dupsResp?.groups[2].isVerified == false
              && Set(dupSel.keys) == ["/a/1", "/a/3", "/b/2"] && dupSel["/a/1"] == 50_000_000
              && dupsResp.flatMap { duplicateNewestPath($0.groups[0]) } == "/a/2", "\(dupSel)")
        let deleted: FSDeleteResponse? = decode(#"{ "ok": true, "freedBytes": 123, "results": [ { "path": "/a", "ok": true, "sizeBytes": 1, "error": null }, { "path": "/b", "ok": false, "error": "protected path" } ] }"#)
        let refused: AgentErrorBody? = decode(#"{"ok": false, "error": "app is running"}"#)
        check("deep: delete results and error bodies decode",
              deleted?.freedBytes == 123 && deleted?.results?.filter { !$0.ok }.first?.error == "protected path"
              && deleted?.results?.last?.sizeBytes == nil && refused?.error == "app is running")
        let appsResp: AppsListResponse? = decode(#"{ "ok": true, "apps": [ { "name": "Slack", "path": "/Applications/Slack.app", "bundleId": "com.tinyspeck.slackmacgap", "version": "4.41", "sizeBytes": 1, "leftoverBytes": 1, "system": false, "leftovers": [ { "path": "~/Library/Caches/com.tinyspeck.slackmacgap", "sizeBytes": 1 } ] }, { "name": "Safari", "path": "/Applications/Safari.app", "sizeBytes": 9, "leftoverBytes": 0, "system": true } ] }"#)
        let linuxApps: AppsListResponse? = decode(#"{"ok": true, "apps": [], "unsupported": true}"#)
        check("deep: apps decode with leftovers, system flag and Linux 'unsupported'",
              appsResp?.apps.first?.totalBytes == 2 && appsResp?.apps.first?.leftovers?.count == 1
              && appsResp?.apps.first?.isSystem == false && appsResp?.apps.last?.isSystem == true
              && appsResp?.apps.last?.leftovers == nil && linuxApps?.unsupported == true && linuxApps?.apps.isEmpty == true)
        let health: AgentHealthInfo? = decode(#"{"ok":true,"version":"2.1.0","uptime":12}"#)
        check("deep: agent version gate", health?.version == "2.1.0"
              && agentVersionAtLeast("2.1.0", "2.1.0") && agentVersionAtLeast("2.10.1", "2.1.0") && agentVersionAtLeast("v3", "2.1.0")
              && agentVersionAtLeast("2.1.0-beta", "2.1.0") && !agentVersionAtLeast("2.0.9", "2.1.0")
              && !agentVersionAtLeast("2", "2.1.0") && !agentVersionAtLeast("dev", "2.1.0"))
        check("deep: breadcrumbs from the scan root",
              diskBreadcrumbs(root: "/Users/demo", path: "/Users/demo/Library/Caches").map(\.path)
                == ["/Users/demo", "/Users/demo/Library", "/Users/demo/Library/Caches"]
              && diskBreadcrumbs(root: "/", path: "/var/log").map(\.name) == ["/", "var", "log"]
              && diskBreadcrumbs(root: "/Users/demo/", path: "/Users/demo").count == 1
              && diskBreadcrumbs(root: "/a", path: "/b/c").count == 1)
        check("deep: typed scan paths", normalizeScanPath(" ~/Downloads/ ", home: "/Users/demo") == "/Users/demo/Downloads"
              && normalizeScanPath("~", home: "/home/pi") == "/home/pi" && normalizeScanPath("//var//log", home: nil) == "/var/log"
              && normalizeScanPath("Downloads", home: "/x") == nil && normalizeScanPath("~/x", home: nil) == nil
              && normalizeScanPath("/", home: nil) == "/")
        let pi = HostEnvironment(id: "raspberry-pi", name: "Raspberry Pi", rdpHost: "rpi.tail.ts.net", sshTargets: ["pi@rpi-ts", "rpi"],
                                 sessionPort: 3390, sessionFingerprint: "", lanHost: "192.168.1.20", tailscaleName: "rpi")
        check("deep: agent hosts per environment",
              agentHostCandidates(.localMac(), reportedTailscaleIP: "100.1.1.1") == ["127.0.0.1"]
              && agentHostCandidates(pi, reportedTailscaleIP: nil)
                == ["100.64.0.20", "rpi.tail.ts.net", "rpi", "192.168.1.20", "rpi-ts"]
              && agentHostCandidates(env, reportedTailscaleIP: "100.64.0.10").first == "100.64.0.10"
              && agentHostCandidates(env, reportedTailscaleIP: "100.64.0.10").filter { $0 == "100.64.0.10" }.count == 1,
              "\(agentHostCandidates(pi, reportedTailscaleIP: nil)) \(agentHostCandidates(env, reportedTailscaleIP: "100.64.0.10"))")

        // Jobs API and Android (agent ≥ 2.2).
        let jobStart: JobStartResponse? = decode(#"{ "ok": true, "id": "j-1795290348-3" }"#)
        let runningJSON = #"{ "ok": true, "id": "j-1", "label": "Atualizar todos (Homebrew Casks)", "command": "package-action", "status": "running", "startedAt": 1795290348, "endedAt": null, "elapsedMs": 4210, "log": "==> Upgrading calibre\n", "offset": 18234, "exitCode": null, "result": null, "reason": null }"#
        let failedJSON = #"{ "ok": true, "id": "j-2", "status": "failed", "elapsedMs": 31000, "log": "a\n\nError: Another active Homebrew process\n", "offset": 9, "exitCode": 1, "result": { "ok": false, "auth": true, "output": "Error: lock" }, "reason": "Outro processo do Homebrew está em execução" }"#
        let runningJob: JobStatus? = decode(runningJSON)
        let failedJob: JobStatus? = decode(failedJSON)
        let jobResult = jobResultData(Data(failedJSON.utf8)).flatMap { try? JSONDecoder().decode(ActionResult.self, from: $0) }
        check("jobs: start and status decode; result re-decodes as the command's type",
              jobStart?.id == "j-1795290348-3" && runningJob?.isRunning == true && runningJob?.offset == 18234
              && runningJob?.exitCode == nil && jobResultData(Data(runningJSON.utf8)) == nil
              && failedJob?.isRunning == false && failedJob?.exitCode == 1
              && jobResult?.ok == false && jobResult?.auth == true && jobResult?.output == "Error: lock")
        let jobList: JobListResponse? = decode(#"{ "ok": true, "jobs": [ {"id":"j-2","label":"Limpeza","command":"cleanup-run","status":"timeout","startedAt":1,"endedAt":3601,"elapsedMs":3600000,"reason":"Tempo esgotado após 3600s"}, {"id":"j-1","status":"succeeded"} ] }"#)
        check("jobs: list decodes with optional fields", jobList?.jobs.count == 2 && jobList?.jobs.first?.reason == "Tempo esgotado após 3600s"
              && jobList?.jobs.last?.label == nil)
        let timeoutText = jobFailureSummary(status: "timeout", reason: nil, log: "x\n==> Downloading y\n  stuck  \n", elapsedMs: 300_000)
        check("jobs: failure text always carries the reason and the last log lines",
              jobFailureSummary(status: "failed", reason: "Falha de rede ao baixar", log: "1\n2\n3\n4\n", elapsedMs: nil)
                == "Falha de rede ao baixar · 2 ⏎ 3 ⏎ 4"
              && timeoutText.hasPrefix("Tempo esgotado após 5m") && timeoutText.hasSuffix("==> Downloading y ⏎ stuck")
              && jobFailureSummary(status: "timeout", reason: nil, log: "", elapsedMs: nil) == "Tempo esgotado · nenhuma saída registrada"
              && lastLogLines("a\n\n b \n", 5) == ["a", "b"] && jobStatusTitle("cancelled") == "Cancelada"
              && jobIsRunning("running") && !jobIsRunning("lost"), timeoutText)
        check("jobs: password travels in job params only over loopback or the tailnet",
              agentTransportIsPrivate(URL(string: "http://127.0.0.1:7420")) && agentTransportIsPrivate(URL(string: "http://100.64.0.20:7420"))
              && agentTransportIsPrivate(URL(string: "http://demo-rpi.example.ts.net:7420"))
              && !agentTransportIsPrivate(URL(string: "http://192.168.1.160:7420"))
              && !agentTransportIsPrivate(URL(string: "http://demorpi.local:7420"))
              && !agentTransportIsPrivate(URL(string: "http://100.200.1.1:7420")) && !agentTransportIsPrivate(nil))
        let phones: AndroidDevicesResponse? = decode(#"{ "ok": true, "devices": [ { "serial": "TESTSERIAL001", "state": "device", "model": "SM-S926B", "transport": "usb", "dataTotalBytes": 100, "dataFreeBytes": 40 }, { "serial": "X", "state": "unauthorized" } ] }"#)
        let noAdb: AndroidDevicesResponse? = decode(#"{"ok":true,"devices":[],"unsupported":true}"#)
        let trim: AndroidTrimResponse? = decode(#"{ "ok": true, "freedBytes": 123, "freeBefore": 1, "freeAfter": 124 }"#)
        let wifi: AndroidWifiResponse? = decode(#"{ "ok": true, "address": "100.64.0.40:5555" }"#)
        check("android: devices, trim-caches and enable-wifi decode",
              phones?.devices.first?.ready == true && phones?.devices.first?.dataFreeBytes == 40 && phones?.devices.last?.ready == false
              && phones?.devices.last?.model == nil && noAdb?.unsupported == true && trim?.freedBytes == 123 && trim?.freeAfter == 124
              && wifi?.address == "100.64.0.40:5555")

        // LAN Devices & Wake-on-LAN (via Raspberry Pi bridge).
        let lanResp: LanDevicesResponse? = decode(#"""
        {
          "ok": true,
          "subnet": "192.168.1.0/24",
          "broadcast": "192.168.1.255",
          "interface": "eth0",
          "scannedAt": "2026-11-22T18:00:00Z",
          "devices": [
            {
              "id": "homelab",
              "name": "DemoHomeLab",
              "hostname": "DemoHomeLab",
              "ip": "192.168.1.38",
              "altIps": ["192.168.1.160"],
              "mac": "02:AA:BB:00:00:01",
              "altMacs": ["02:00:00:00:00:02"],
              "vendor": "GIGA-BYTE / Intel",
              "role": "server",
              "online": false,
              "pingMs": null,
              "sshOpen": false,
              "agentOpen": false,
              "filevaultLocked": false,
              "tailscaleIp": "100.64.0.10",
              "tailscaleName": "demo-homelab",
              "tailscaleOnline": false,
              "wolCapable": true,
              "managedHost": "homelab",
              "capabilities": ["ping", "wake", "suspend", "reboot", "poweroff"],
              "known": true,
              "lastSeen": "2026-11-22T17:30:00Z"
            },
            {
              "id": "mac",
              "name": "Mac mini M4",
              "hostname": "Demo-Mac-mini",
              "ip": "192.168.1.49",
              "mac": "02:00:00:00:00:03",
              "vendor": "Apple",
              "role": "workstation",
              "online": true,
              "pingMs": 1.4,
              "sshOpen": true,
              "agentOpen": false,
              "filevaultLocked": true,
              "tailscaleIp": "100.64.0.30",
              "tailscaleName": "demo-mac",
              "tailscaleOnline": false,
              "wolCapable": true,
              "managedHost": "mac",
              "capabilities": ["ping", "wake", "suspend", "reboot", "poweroff", "unlock-filevault"],
              "known": true
            },
            {
              "id": "tv",
              "name": "Samsung TV",
              "ip": "192.168.1.150",
              "mac": "02:00:00:00:00:04",
              "vendor": "Samsung",
              "role": "tv",
              "online": true,
              "pingMs": 3.2
            }
          ]
        }
        """#)
        let lanDevs = lanResp?.devices ?? []
        check("lan: devices response decodes full and minimal entries with safe defaults",
              lanResp?.ok == true && lanResp?.subnet == "192.168.1.0/24" && lanResp?.broadcast == "192.168.1.255"
              && lanDevs.count == 3
              && lanDevs[0].id == "homelab" && lanDevs[0].wolCapable == true && lanDevs[0].isManaged == true && lanDevs[0].online == false
              && lanDevs[1].filevaultLocked == true && lanDevs[1].canUnlockFileVault == true && lanDevs[1].altIps.isEmpty
              && lanDevs[2].isManaged == false && lanDevs[2].sshOpen == false && lanDevs[2].capabilities.isEmpty
              && lanDevs[2].roleTitle == "TV")
        check("lan: filter by status, managed and search query",
              filterLanDevices(lanDevs, filter: .all, search: "").count == 3
              && filterLanDevices(lanDevs, filter: .online, search: "").map(\.id) == ["mac", "tv"]
              && filterLanDevices(lanDevs, filter: .offline, search: "").map(\.id) == ["homelab"]
              && filterLanDevices(lanDevs, filter: .managed, search: "").map(\.id) == ["homelab", "mac"]
              && filterLanDevices(lanDevs, filter: .all, search: "02:aa:bb").map(\.id) == ["homelab"]
              && filterLanDevices(lanDevs, filter: .all, search: "192.168.1.160").map(\.id) == ["homelab"]
              && filterLanDevices(lanDevs, filter: .all, search: "samsung").map(\.id) == ["tv"])
        let wakeOK: LanWakeResponse? = decode(#"{"ok":true,"deviceId":"homelab","macs":["02:AA:BB:00:00:01"],"broadcast":"192.168.1.255","packetsSent":3,"onlineAfterWait":true,"waitedSec":11.5,"output":"Sending magic packet"}"#)
        let wakeErr: LanWakeResponse? = decode(#"{"ok":false,"error":"MAC inválido"}"#)
        check("lan: wake response decodes success and error payloads",
              wakeOK?.ok == true && wakeOK?.packetsSent == 3 && wakeOK?.onlineAfterWait == true
              && wakeOK?.waitedSec == 11.5 && wakeOK?.macs == ["02:AA:BB:00:00:01"]
              && wakeErr?.ok == false && wakeErr?.packetsSent == 0 && wakeErr?.error == "MAC inválido")
        let pingAct: LanDeviceActionResponse? = decode(#"{"ok":true,"action":"ping","deviceId":"mac","ip":"192.168.1.49","online":true,"pingMs":0.8,"sshOpen":true,"agentOpen":false,"filevaultLocked":true,"openPorts":[22]}"#)
        let fvAct: LanDeviceActionResponse? = decode(#"{"ok":true,"action":"unlock-filevault","unlocked":true,"auth":true,"output":"FileVault desbloqueado."}"#)
        check("lan: device action decodes ping and filevault unlock",
              pingAct?.ok == true && pingAct?.online == true && pingAct?.filevaultLocked == true && pingAct?.openPorts == [22]
              && fvAct?.ok == true && fvAct?.unlocked == true && fvAct?.auth == true)
        let rpiCands = rpiAgentCandidates(environments: [env, pi])
        check("lan: rpi bridge candidates include configured and fallback hosts without duplicates",
              rpiCands.contains("100.64.0.20") && rpiCands.contains("192.168.1.123")
              && rpiCands.contains("demo-rpi.example.ts.net")
              && Set(rpiCands).count == rpiCands.count)

        // PS4 and Smart TV environments & models.
        let ps4Env: HostEnvironment? = decode(#"""
        {
          "id": "ps4-demo",
          "name": "PS4-Demo",
          "platform": "ps4",
          "lanHost": "192.168.1.92",
          "macAddress": "02:00:00:00:00:06",
          "rdpHost": "",
          "sessionFingerprint": "",
          "sessionPort": 0,
          "sshTargets": []
        }
        """#)
        let tvSamsungEnv: HostEnvironment? = decode(#"""
        {
          "id": "tv-quarto",
          "name": "TV Sala",
          "platform": "tv",
          "lanHost": "192.168.1.150",
          "macAddress": "02:00:00:00:00:04",
          "tvBrand": "samsung",
          "tvDeviceId": "tv",
          "rdpHost": "",
          "sessionFingerprint": "",
          "sessionPort": 0,
          "sshTargets": []
        }
        """#)
        let tvLgEnv: HostEnvironment? = decode(#"""
        {
          "id": "lg-webos-tv",
          "name": "LG webOS TV",
          "platform": "tv",
          "lanHost": "192.168.1.94",
          "macAddress": "02:00:00:00:00:05",
          "tvBrand": "lg",
          "tvDeviceId": "lg-tv",
          "rdpHost": "",
          "sessionFingerprint": "",
          "sessionPort": 0,
          "sshTargets": []
        }
        """#)
        check("devices: HostEnvironment decodes ps4 and tv platforms with helpers and dock tabs",
              ps4Env?.isPs4 == true && ps4Env?.isTv == false && ps4Env?.isSpecialDevice == true
              && ps4Env?.macAddress == "02:00:00:00:00:06" && ps4Env?.menuSymbol == "gamecontroller.fill"
              && tvSamsungEnv?.isTv == true && tvSamsungEnv?.isPs4 == false && tvSamsungEnv?.isSpecialDevice == true
              && tvSamsungEnv?.tvBrand == "samsung" && tvSamsungEnv?.tvDeviceId == "tv" && tvSamsungEnv?.menuSymbol == "tv.fill"
              && tvLgEnv?.isTv == true && tvLgEnv?.tvBrand == "lg" && tvLgEnv?.tvDeviceId == "lg-tv"
              && MainSection.available(for: ps4Env ?? .placeholder) == [.dashboard, .files, .network, .setup]
              && MainSection.available(for: tvSamsungEnv ?? .placeholder) == [.dashboard, .network, .setup])

        let ps4Status: Ps4StatusResponse? = decode(#"""
        {
          "ok": true,
          "ip": "192.168.1.92",
          "mac": "02:00:00:00:00:06",
          "online": true,
          "state": "awake",
          "pingMs": 1.8,
          "hostName": "PS4-Demo",
          "hostId": "AABBCCDD",
          "firmware": "11.52",
          "runningApp": "CUSA00419",
          "ports": { "ftp": true, "binLoader": true, "klog": false, "remotePlay": true },
          "webdavUrl": "https://homelab.sua-tailnet.ts.net:8465",
          "plugins": ["afr.prx", "fps_counter.prx"],
          "apps": ["CUSA00419", "CUSA07408"],
          "appsCount": 2,
          "configIni": "[default]\nserver_ftp=1\n"
        }
        """#)
        let ps4Standby: Ps4StatusResponse? = decode(#"{"ok":true,"online":true,"state":"standby"}"#)
        check("ps4: status decodes full and minimal payloads",
              ps4Status?.ok == true && ps4Status?.isAwake == true && ps4Status?.firmware == "11.52"
              && ps4Status?.runningApp == "CUSA00419" && ps4Status?.ports.ftp == true && ps4Status?.ports.binLoader == true
              && ps4Status?.ports.klog == false && ps4Status?.ports.remotePlay == true
              && ps4Status?.plugins == ["afr.prx", "fps_counter.prx"] && ps4Status?.appsCount == 2
              && ps4Standby?.isStandby == true && ps4Standby?.stateTitle == "Repouso" && ps4Standby?.ports.ftp == false)

        let ps4Ls: Ps4FsResponse? = decode(#"""
        {
          "ok": true,
          "path": "/data/GoldHEN",
          "parent": "/data",
          "entries": [
            { "name": "plugins", "path": "/data/GoldHEN/plugins", "isDir": true, "size": 0, "modified": "2026-11-22" },
            { "name": "config.ini", "path": "/data/GoldHEN/config.ini", "isDir": false, "size": 128 }
          ]
        }
        """#)
        let ps4Cat: Ps4FsResponse? = decode(#"{"ok":true,"path":"/data/GoldHEN/config.ini","content":"[default]\n","size":10,"truncated":false}"#)
        let ps4Act: Ps4ActionResponse? = decode(#"{"ok":true,"action":"klog","output":"[GoldHEN] ready\n"}"#)
        check("ps4: fs ls/cat and action responses decode",
              ps4Ls?.ok == true && ps4Ls?.parent == "/data" && ps4Ls?.entries.count == 2
              && ps4Ls?.entries[0].isDir == true && ps4Ls?.entries[1].size == 128
              && ps4Cat?.ok == true && ps4Cat?.content == "[default]\n" && ps4Cat?.truncated == false
              && ps4Act?.ok == true && ps4Act?.action == "klog" && ps4Act?.output == "[GoldHEN] ready\n")

        let tvStatusSamsung: TvStatusResponse? = decode(#"""
        {
          "ok": true,
          "id": "tv",
          "ip": "192.168.1.150",
          "mac": "02:00:00:00:00:04",
          "brand": "samsung",
          "name": "TV Sala",
          "model": "DEMO-TV-55",
          "os": "Tizen",
          "online": true,
          "powerState": "on",
          "paired": false,
          "pingMs": 2.4,
          "ports": [8001, 8002],
          "apps": [{"id": "youtube", "name": "YouTube", "icon": "youtube"}],
          "inputs": [{"id": "HDMI_1", "name": "HDMI 1"}],
          "resolution": "3840x2160",
          "wifiMac": "02:00:00:00:00:04",
          "tokenAuthSupport": true
        }
        """#)
        let tvStatusLg: TvStatusResponse? = decode(#"""
        {
          "ok": true,
          "id": "lg-tv",
          "ip": "192.168.1.94",
          "mac": "02:00:00:00:00:05",
          "brand": "lg",
          "name": "LG webOS TV",
          "model": "OLED55C1",
          "os": "webOS",
          "online": true,
          "powerState": "standby",
          "paired": true,
          "volume": 22,
          "muted": false,
          "currentApp": "youtube.leanback.v4",
          "ports": [3000, 3001]
        }
        """#)
        let tvActPair: TvActionResponse? = decode(#"{"ok":true,"paired":true,"message":"TV pareada"}"#)
        let tvActNeedPair: TvActionResponse? = decode(#"{"ok":false,"needsPairing":true,"error":"Aceite na TV"}"#)
        check("tv: status and action responses decode for Samsung Tizen and LG webOS",
              tvStatusSamsung?.ok == true && tvStatusSamsung?.model == "DEMO-TV-55"
              && tvStatusSamsung?.resolution == "3840x2160" && tvStatusSamsung?.paired == false
              && tvStatusSamsung?.tokenAuthSupport == true && tvStatusSamsung?.apps.first?.id == "youtube"
              && tvStatusLg?.isStandby == true && tvStatusLg?.paired == true && tvStatusLg?.volume == 22
              && tvStatusLg?.muted == false && tvStatusLg?.currentApp == "youtube.leanback.v4"
              && tvActPair?.ok == true && tvActPair?.paired == true
              && tvActNeedPair?.ok == false && tvActNeedPair?.needsPairing == true)

    print(failures == 0 ? "\nall checks passed" : "\n\(failures) check(s) failed")
    return failures == 0 ? 0 : 1
}
