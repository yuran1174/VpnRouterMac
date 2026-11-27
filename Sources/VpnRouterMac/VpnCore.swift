import Foundation
import Network
import Combine

final class VpnCore: ObservableObject {
    @Published var services: [VpnService] = []
    @Published var selectedService: VpnService?
    @Published var rules: [RuleEntry] = []
    @Published var log: String = ""
    @Published var hostText: String = ""
    @Published var mtuText: String = "1400"
    @Published var selectedRuleID: String?
    @Published var editingOriginalTarget: String? = nil
    @Published var defaultRouteTarget: String = VpnCore.directServiceName {
        didSet { UserDefaults.standard.set(defaultRouteTarget, forKey: "VpnRouterMac.defaultRouteTarget") }
    }

    // Синтетический "сервис" для явного "без VPN, напрямую" — доступен и как цель
    // маршрута по умолчанию, и как цель для отдельного правила (обойти любой VPN).
    static let directServiceID = "__direct__"
    static let directServiceName = "Напрямую (без VPN)"

    private let configDir: URL
    private var rulesURL: URL { configDir.appendingPathComponent("rules.json") }

    private var monitor: NWPathMonitor?
    private var debounceWorkItem: DispatchWorkItem?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        configDir = appSupport.appendingPathComponent("VpnRouterMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        loadRules()
        defaultRouteTarget = UserDefaults.standard.string(forKey: "VpnRouterMac.defaultRouteTarget") ?? VpnCore.directServiceName
        startNetworkWatcher()
    }

    // ---------- Логирование ----------

    func appendLog(_ text: String) {
        DispatchQueue.main.async {
            self.log += text + "\n"
        }
    }

    // ---------- Запуск процессов ----------

    private func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            return (-1, "\(error)")
        }
        // Важно: читаем pipe ДО waitUntilExit. Если делать наоборот, команда с
        // большим выводом (например, ps aux) блокируется на записи, как только
        // заполнит буфер pipe (~64 КБ), а мы в это время ждём её завершения —
        // классический deadlock Process/Pipe, оба ждут друг друга вечно.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        return (p.terminationStatus, out)
    }

    // Выполняет привилегированную команду.
    // Сначала пробуем без пароля (сработает, если в /etc/sudoers.d прописан NOPASSWD
    // для /sbin/route — см. инструкцию в README) — тогда работа не прерывается диалогами.
    // Если не настроено — как и раньше, показываем системный диалог пароля
    // (macOS сам предложит Touch ID, если он включён на этом Маке).
    private func runPrivileged(_ path: String, _ args: [String], interactive: Bool = true) -> (success: Bool, output: String) {
        // sudo -n сверяет разрешение NOPASSWD по точному пути исполняемого файла (argv[0]).
        // Раньше здесь была обёртка "/bin/sh -c <строка>" — sudo видел команду "/bin/sh",
        // а не "/sbin/route", поэтому правило NOPASSWD не подходило и пароль спрашивался всегда.
        // Вызываем нужный бинарник напрямую, без shell — тогда сверка проходит.
        let (sudoStatus, sudoOutput) = run("/usr/bin/sudo", ["-n", path] + args)
        if sudoStatus == 0 {
            return (true, sudoOutput)
        }
        guard interactive else { return (false, sudoOutput) }

        let command = ([path] + args).joined(separator: " ")
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        guard let scriptObject = NSAppleScript(source: script) else {
            return (false, "Не удалось создать AppleScript")
        }
        var errorDict: NSDictionary?
        let result = scriptObject.executeAndReturnError(&errorDict)
        if let errorDict = errorDict {
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "\(errorDict)"
            return (false, message)
        }
        return (true, result.stringValue ?? "")
    }

    // ---------- VPN-сервисы (scutil) ----------

    func refreshServices(completion: (() -> Void)? = nil) {
        DispatchQueue.global().async {
            let list = self.parseServiceList()
            var withDevices: [VpnService] = []
            for var svc in list {
                if svc.connected {
                    svc.device = self.deviceForService(svc.name)
                    if let device = svc.device {
                        (svc.localAddr, svc.peerAddr) = self.addressesForDevice(device)
                    }
                }
                withDevices.append(svc)
            }
            // Новые IKEv2-профили, добавленные через упрощённый экран VPN в System Settings,
            // не регистрируются ни в "scutil --nc", ни в "networksetup" — только поднимают
            // интерфейс ipsec0 напрямую через NEVPNManager. Ищем его отдельно.
            if let ikev2 = self.detectSystemIkev2() {
                withDevices.append(ikev2)
            }
            // Сторонние VPN-клиенты (например, Happ) поднимают свой собственный
            // utun-интерфейс напрямую через NetworkExtension, без регистрации
            // где-либо ещё — ищем такие отдельно, среди ещё не опознанных интерфейсов.
            let knownDevices = Set(withDevices.compactMap { $0.device })
            withDevices.append(contentsOf: self.detectGenericTunnels(excluding: knownDevices))
            // Синтетическая запись "напрямую" — доступна и для маршрута по умолчанию,
            // и как цель для отдельного правила, чтобы явно обойти любой VPN.
            withDevices.append(VpnService(id: VpnCore.directServiceID, name: VpnCore.directServiceName, connected: true))

            // Список в интерфейсе обновляем СРАЗУ — ещё до того, как трогаем таблицу
            // маршрутизации. Если починка маршрута зависнет или потребует пароль,
            // выпадающие списки VPN всё равно не останутся пустыми.
            DispatchQueue.main.async {
                let previouslySelected = self.selectedService?.id
                self.services = withDevices
                if let previouslySelected, let match = withDevices.first(where: { $0.id == previouslySelected }) {
                    self.selectedService = match
                } else {
                    self.selectedService = withDevices.first(where: { $0.connected }) ?? withDevices.first
                }
                completion?()
            }

            self.enforceDefaultRoute(using: withDevices)
        }
    }

    private func isVpnLikeInterface(_ iface: String) -> Bool {
        iface.hasPrefix("ipsec") || iface.hasPrefix("utun") || iface.hasPrefix("ppp")
    }

    // Ищет "обычный" (не-VPN) шлюз по умолчанию среди всех записей "default"
    // в таблице маршрутизации — тот, что ведёт через обычный en0/Wi-Fi интерфейс.
    private func directGatewayArgs() -> [String]? {
        let (_, nsOut) = run("/usr/sbin/netstat", ["-nr"])
        for line in nsOut.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 4, parts[0] == "default" else { continue }
            let gw = parts[1]
            let ifc = parts[3]
            let gwLooksLikeIPv4 = gw.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
            if !isVpnLikeInterface(ifc), gwLooksLikeIPv4 {
                return [gw]
            }
        }
        return nil
    }

    private func currentDefaultInterface() -> String? {
        let (status, getOut) = run("/sbin/route", ["-n", "get", "default"])
        guard status == 0,
              let ifaceRange = getOut.range(of: #"interface:\s*(\S+)"#, options: .regularExpression) else { return nil }
        return getOut[ifaceRange]
            .replacingOccurrences(of: "interface:", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    // Если текущий default-маршрут ведёт через VPN-интерфейс (ipsec0/utun/ppp),
    // убирает его и восстанавливает обычный шлюз (не-VPN).
    private func fixDefaultRouteIfHijacked() {
        guard let iface = currentDefaultInterface(), isVpnLikeInterface(iface) else { return }
        guard let direct = directGatewayArgs() else { return }
        _ = runPrivileged("/sbin/route", ["delete", "default"], interactive: false)
        let (ok, output) = runPrivileged("/sbin/route", ["add", "default"] + direct, interactive: false)
        if !ok {
            appendLog("Не удалось тихо восстановить обычный шлюз (нужен ручной sudo route): \(output)")
        }
    }

    // Направляет трафик по умолчанию туда, что выбрано в defaultRouteTarget:
    // либо явно "напрямую" (убираем VPN из default, если он его захватил себе),
    // либо через конкретный VPN-сервис по имени, если сам он default не берёт
    // (Happ или L2TP — в отличие от full-tunnel IKEv2, который делает это сам).
    private func enforceDefaultRoute(using services: [VpnService]) {
        if defaultRouteTarget == VpnCore.directServiceName {
            fixDefaultRouteIfHijacked()
            return
        }
        guard let service = services.first(where: { $0.name == defaultRouteTarget && $0.connected }) else {
            return
        }
        if let iface = currentDefaultInterface(), let device = service.device, iface == device { return }
        let args = gatewayArgs(for: service)
        guard !args.isEmpty else { return }
        _ = runPrivileged("/sbin/route", ["delete", "default"], interactive: false)
        let (ok, output) = runPrivileged("/sbin/route", ["add", "default"] + args, interactive: false)
        if !ok {
            appendLog("Не удалось тихо направить трафик по умолчанию через \(service.name) (нужен ручной sudo route): \(output)")
        }
    }

    // Сторонние VPN-клиенты в режиме TUN (например, Happ / Xray TUN) создают
    // свой utun-интерфейс напрямую через NetworkExtension — их не видно ни в
    // scutil, ни в networksetup. При этом такой интерфейс может вообще не иметь
    // "настоящего" IPv4-адреса (Xray TUN гоняет IPv4-пакеты через IPv6-only
    // интерфейс на уровне пользовательского сетевого стека) — поэтому искать
    // его по IP бессмысленно. Вместо этого спрашиваем у системы напрямую, какой
    // utun сейчас реально открыт процессом Happ (через lsof по его PID).
    private func detectGenericTunnels(excluding knownDevices: Set<String>) -> [VpnService] {
        let (pgrepStatus, pgrepOut) = run("/usr/bin/pgrep", ["-i", "happ"])
        guard pgrepStatus == 0 else { return [] }
        let pids = pgrepOut.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        var foundDevices: Set<String> = []
        for pid in pids {
            let (lsofStatus, lsofOut) = run("/usr/sbin/lsof", ["-p", pid])
            guard lsofStatus == 0 else { continue }
            for line in lsofOut.split(separator: "\n") {
                if let range = line.range(of: #"utun\d+"#, options: .regularExpression) {
                    foundDevices.insert(String(line[range]))
                }
            }
        }
        var result: [VpnService] = []
        for device in foundDevices where !knownDevices.contains(device) {
            let (local, peer) = addressesForDevice(device)
            result.append(VpnService(id: "generic-\(device)", name: "Happ", connected: true, device: device, localAddr: local, peerAddr: peer))
        }
        return result
    }

    private func detectSystemIkev2() -> VpnService? {
        let (status, out) = run("/sbin/ifconfig", ["ipsec0"])
        guard status == 0, out.contains("inet ") else { return nil }
        let device = "ipsec0"
        let (local, peer) = addressesForDevice(device)
        guard local != nil else { return nil }
        return VpnService(id: "system-ikev2-ipsec0", name: "Faktorium", connected: true, device: device, localAddr: local, peerAddr: peer)
    }

    private func parseServiceList() -> [VpnService] {
        let (_, out) = run("/usr/sbin/scutil", ["--nc", "list"])
        var result: [VpnService] = []
        let regex = try? NSRegularExpression(pattern: #"\(([^)]+)\)\s+([0-9A-Fa-f-]+)\s+.*?"([^"]+)""#)
        for line in out.split(separator: "\n") {
            let s = String(line)
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            guard let match = regex?.firstMatch(in: s, range: range) else { continue }
            func group(_ i: Int) -> String {
                guard let r = Range(match.range(at: i), in: s) else { return "" }
                return String(s[r])
            }
            let status = group(1).trimmingCharacters(in: .whitespaces)
            let uuid = group(2)
            let name = group(3)
            result.append(VpnService(id: uuid, name: name, connected: status == "Connected"))
        }
        return result
    }

    private func deviceForService(_ name: String) -> String? {
        let (_, out) = run("/usr/sbin/scutil", ["--nc", "status", name])
        if let range = out.range(of: #"(utun|ppp|ipsec)\d+"#, options: .regularExpression) {
            return String(out[range])
        }
        return nil
    }

    private func addressesForDevice(_ device: String) -> (local: String?, peer: String?) {
        let (_, out) = run("/sbin/ifconfig", [device])
        guard let range = out.range(of: #"inet \d+\.\d+\.\d+\.\d+( --> \d+\.\d+\.\d+\.\d+)?"#, options: .regularExpression) else {
            return (nil, nil)
        }
        let parts = String(out[range]).split(separator: " ").map(String.init)
        let local = parts.count > 1 ? parts[1] : nil
        let peer = parts.count > 3 ? parts[3] : nil
        return (local, peer)
    }

    // ---------- Хранилище правил ----------

    private func loadRules() {
        guard let data = try? Data(contentsOf: rulesURL) else { return }
        if let decoded = try? JSONDecoder().decode([RuleEntry].self, from: data) {
            rules = decoded
        }
    }

    private func saveRules() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: rulesURL)
    }

    // ---------- Резолвинг ----------

    private func isIPv4(_ s: String) -> Bool {
        IPv4Address(s) != nil
    }

    private func resolveIPs(_ target: String) -> [String] {
        if isIPv4(target) { return [target] }
        let host = Host(name: target)
        return host.addresses.filter { isIPv4($0) }
    }

    // Разбирает "192.168.10.5/24" в канонический адрес сети "192.168.10.0/24"
    // (обнуляет биты узла по маске), либо nil, если это не похоже на подсеть.
    private func normalizedCIDR(_ s: String) -> String? {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let prefix = Int(parts[1]), prefix >= 0, prefix <= 32,
              isIPv4(String(parts[0])) else { return nil }
        let octets = String(parts[0]).split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }
        var value: UInt32 = 0
        for o in octets { value = (value << 8) | UInt32(o) }
        let mask: UInt32 = prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix))
        let network = value & mask
        let a = UInt8((network >> 24) & 0xFF)
        let b = UInt8((network >> 16) & 0xFF)
        let c = UInt8((network >> 8) & 0xFF)
        let d = UInt8(network & 0xFF)
        return "\(a).\(b).\(c).\(d)/\(prefix)"
    }

    // ---------- Маршруты ----------

    private func gatewayArgs(for service: VpnService) -> [String] {
        if let peer = service.peerAddr { return [peer] }
        if let device = service.device { return ["-interface", device] }
        return []
    }

    private func addRoute(ip: String, service: VpnService) -> Bool {
        let args: [String]
        if service.id == VpnCore.directServiceID {
            guard let direct = directGatewayArgs() else {
                appendLog("Не нашёл обычный (не-VPN) шлюз для \(ip).")
                return false
            }
            args = direct
        } else {
            args = gatewayArgs(for: service)
        }
        guard !args.isEmpty else { return false }
        removeRouteSilently(ip: ip)
        let (ok, output) = runPrivileged("/sbin/route", ["add", "-host", ip] + args)
        if !ok { appendLog("Маршрут для \(ip) не добавлен: \(output)") }
        return ok
    }

    private func removeRouteSilently(ip: String) {
        _ = runPrivileged("/sbin/route", ["delete", "-host", ip])
    }

    // Маршрут для целой подсети (например, офисной сети за VPN) — чтобы не
    // прописывать каждый IP в ней отдельно.
    private func addSubnetRoute(cidr: String, service: VpnService) -> Bool {
        let args: [String]
        if service.id == VpnCore.directServiceID {
            guard let direct = directGatewayArgs() else {
                appendLog("Не нашёл обычный (не-VPN) шлюз для подсети \(cidr).")
                return false
            }
            args = direct
        } else {
            args = gatewayArgs(for: service)
        }
        guard !args.isEmpty else { return false }
        removeSubnetRouteSilently(cidr: cidr)
        let (ok, output) = runPrivileged("/sbin/route", ["add", "-net", cidr] + args)
        if !ok { appendLog("Маршрут для подсети \(cidr) не добавлен: \(output)") }
        return ok
    }

    private func removeSubnetRouteSilently(cidr: String) {
        _ = runPrivileged("/sbin/route", ["delete", "-net", cidr])
    }

    // ---------- Публичные действия ----------

    func addRule(target rawTarget: String) {
        let target = rawTarget.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else {
            appendLog("Впиши сайт, IP или подсеть (например 192.168.10.0/24).")
            return
        }
        guard let service = selectedService else {
            appendLog("Выбери VPN-подключение.")
            return
        }
        if let cidr = normalizedCIDR(target) {
            DispatchQueue.global().async {
                let ok = self.addSubnetRoute(cidr: cidr, service: service)
                guard ok else {
                    self.appendLog("Не получилось настроить маршрут для подсети \(cidr) — проверь права/sudo.")
                    return
                }
                DispatchQueue.main.async {
                    self.rules.removeAll { $0.target == cidr || $0.target == target }
                    self.rules.append(RuleEntry(target: cidr, isDomain: false, isSubnet: true, serviceName: service.name))
                    self.saveRules()
                    self.appendLog("Готово: подсеть \(cidr) теперь идёт через \(service.name).")
                    self.appendLog("")
                }
            }
            return
        }
        DispatchQueue.global().async {
            self.appendLog("Ищу адрес для \"\(target)\"...")
            let ips = self.resolveIPs(target)
            if ips.isEmpty {
                self.appendLog("Не удалось найти '\(target)'.")
                return
            }
            self.appendLog("Нашёл: \(ips.joined(separator: ", "))")
            var okCount = 0
            for ip in ips {
                if self.addRoute(ip: ip, service: service) { okCount += 1 }
            }
            guard okCount > 0 else {
                self.appendLog("Не получилось настроить маршрут — проверь пароль администратора.")
                return
            }
            DispatchQueue.main.async {
                self.rules.removeAll { $0.target == target }
                self.rules.append(RuleEntry(target: target, isDomain: !self.isIPv4(target), serviceName: service.name))
                self.saveRules()
                self.appendLog("Готово: \"\(target)\" теперь будет открываться через \(service.name).")
                self.appendLog("")
            }
        }
    }

    func removeRule(target rawTarget: String) {
        let target = rawTarget.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else {
            appendLog("Впиши или выбери маршрут, который нужно убрать.")
            return
        }
        DispatchQueue.global().async {
            if let cidr = self.normalizedCIDR(target) {
                self.removeSubnetRouteSilently(cidr: cidr)
            } else {
                let ips = self.resolveIPs(target)
                for ip in ips { self.removeRouteSilently(ip: ip) }
            }
            DispatchQueue.main.async {
                let before = self.rules.count
                self.rules.removeAll { $0.target == target }
                self.saveRules()
                self.appendLog(before != self.rules.count
                    ? "\"\(target)\" убран из особых маршрутов."
                    : "\"\(target)\" не было в списке, но маршрут на всякий случай удалён.")
                self.appendLog("")
            }
        }
    }

    func reapplyAll(silent: Bool = false) {
        DispatchQueue.global().async {
            if self.rules.isEmpty { return }
            if !silent { self.appendLog("Переприменяю сохранённые маршруты...") }
            for rule in self.rules {
                guard let service = self.services.first(where: { $0.name == rule.serviceName && $0.connected }) else {
                    if !silent { self.appendLog("VPN \"\(rule.serviceName)\" сейчас не подключён — \"\(rule.target)\" пропущен.") }
                    continue
                }
                if rule.isSubnet {
                    _ = self.addSubnetRoute(cidr: rule.target, service: service)
                } else {
                    let ips = self.resolveIPs(rule.target)
                    for ip in ips { _ = self.addRoute(ip: ip, service: service) }
                }
            }
            if !silent { self.appendLog("Готово.") }
        }
    }

    // ---------- MTU ----------

    func applyMtu(_ mtu: Int) {
        guard let service = selectedService, let device = service.device else {
            appendLog("Выбери подключённый VPN — нужен его сетевой интерфейс.")
            return
        }
        guard mtu >= 576 && mtu <= 1500 else {
            appendLog("MTU должен быть в пределах 576–1500.")
            return
        }
        DispatchQueue.global().async {
            let (ok, output) = self.runPrivileged("/sbin/ifconfig", [device, "mtu", "\(mtu)"])
            self.appendLog(ok ? "MTU интерфейса \(device) установлен в \(mtu)." : "Не удалось установить MTU: \(output)")
            self.appendLog("")
            if ok {
                DispatchQueue.main.async {
                    self.updateMtuForRules(serviceName: service.name, mtu: mtu)
                }
            }
        }
    }

    func autoMtu(target rawTarget: String) {
        let target = rawTarget.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else {
            appendLog("Выбери сайт в списке или впиши хост/IP — по нему подберём MTU.")
            return
        }
        guard let service = selectedService, let device = service.device else {
            appendLog("Выбери подключённый VPN.")
            return
        }
        DispatchQueue.global().async {
            let ips = self.resolveIPs(target)
            guard let ip = ips.first else {
                self.appendLog("Не удалось найти '\(target)'.")
                return
            }
            self.appendLog("Подбираю MTU для \(service.name) по адресу \(ip) (может занять полминуты)...")
            _ = self.addRoute(ip: ip, service: service)

            guard self.dfPingWorks(ip: ip, payload: 500) else {
                self.appendLog("Не проходит даже маленький пакет — дело не в MTU.")
                return
            }
            var low = 500, high = 1472
            while low < high {
                let mid = (low + high + 1) / 2
                let ok = self.dfPingWorks(ip: ip, payload: mid)
                self.appendLog("  \(mid) байт — \(ok ? "проходит" : "не проходит")")
                if ok { low = mid } else { high = mid - 1 }
            }
            let mtu = low + 28
            self.appendLog("Подобрано: MTU = \(mtu). Применяю...")
            let (ok, output) = self.runPrivileged("/sbin/ifconfig", [device, "mtu", "\(mtu)"])
            self.appendLog(ok ? "Готово: MTU установлен в \(mtu)." : "Не удалось применить: \(output)")
            self.appendLog("")
            if ok {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .mtuAutoDetected, object: mtu)
                    self.updateMtuForRules(serviceName: service.name, mtu: mtu)
                }
            }
        }
    }

    // Обновляет подпись MTU у всех правил, использующих этот VPN
    // (MTU — свойство сетевого интерфейса, общее для всех сайтов через него).
    private func updateMtuForRules(serviceName: String, mtu: Int) {
        var changed = false
        for i in rules.indices where rules[i].serviceName == serviceName {
            rules[i].mtu = mtu
            changed = true
        }
        if changed { saveRules() }
    }

    private func dfPingWorks(ip: String, payload: Int) -> Bool {
        let (status, _) = run("/sbin/ping", ["-D", "-c", "1", "-t", "1", "-s", "\(payload)", ip])
        return status == 0
    }

    // ---------- Слежение за сменой сети ----------

    private func startNetworkWatcher() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] _ in
            self?.debounceReapply()
        }
        m.start(queue: DispatchQueue(label: "VpnRouterMac.NetworkWatcher"))
        self.monitor = m
    }

    private func debounceReapply() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.appendLog("Обнаружена смена сети — обновляю VPN и маршруты...")
            // Запускаем reapplyAll ТОЛЬКО после того, как refreshServices реально
            // закончил опрос scutil/ifconfig, а не по таймеру наугад — раньше здесь
            // был фиксированный asyncAfter(1.0), из-за которого reapplyAll мог
            // увидеть ещё не обновлённый (пустой/старый) список сервисов и решить,
            // что VPN не подключён, хотя на самом деле просто не успел обновиться.
            self.refreshServices {
                self.reapplyAll(silent: true)
                // VPN после смены сети иногда переподключается дольше первой проверки —
                // пробуем ещё раз чуть позже, тихо, не перетирая уже применённые маршруты.
                DispatchQueue.global().asyncAfter(deadline: .now() + 5.0) {
                    self.refreshServices {
                        self.reapplyAll(silent: true)
                    }
                }
            }
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }
}
