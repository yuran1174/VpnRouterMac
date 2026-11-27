import Foundation

// Одно VPN-подключение из Системных настроек (scutil --nc list).
struct VpnService: Identifiable, Hashable {
    var id: String            // UUID сервиса
    var name: String          // то, что видно в Системных настройках
    var connected: Bool
    var device: String? = nil     // напр. utun4 — заполняется, когда подключено
    var localAddr: String? = nil
    var peerAddr: String? = nil
}

// Одна строка в списке "Настроенные маршруты" + запись в файле правил.
struct RuleEntry: Codable, Identifiable, Hashable {
    var id: String { target }
    var target: String        // домен, IP или подсеть вида 192.168.10.0/24, которую ввёл пользователь
    var isDomain: Bool
    var isSubnet: Bool = false // true для записей вида 192.168.10.0/24 — весь диапазон, не отдельный IP
    var serviceName: String   // имя VPN-сервиса, через который направлять
    var mtu: Int? = nil       // последний применённый MTU интерфейса этого VPN (если известен)

    enum CodingKeys: String, CodingKey {
        case target, isDomain, isSubnet, serviceName, mtu
    }

    init(target: String, isDomain: Bool, isSubnet: Bool = false, serviceName: String, mtu: Int? = nil) {
        self.target = target
        self.isDomain = isDomain
        self.isSubnet = isSubnet
        self.serviceName = serviceName
        self.mtu = mtu
    }

    // Старые rules.json, сохранённые до появления поля isSubnet, не содержат
    // этот ключ вообще. Синтезированный декодер Swift в таком случае просто
    // упал бы с ошибкой целиком (дефолтные значения на decode не действуют),
    // из-за чего все ранее сохранённые маршруты "исчезали" при загрузке.
    // Поэтому decode пишем вручную, с decodeIfPresent для новых/опциональных полей.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        target = try c.decode(String.self, forKey: .target)
        isDomain = try c.decode(Bool.self, forKey: .isDomain)
        isSubnet = try c.decodeIfPresent(Bool.self, forKey: .isSubnet) ?? false
        serviceName = try c.decode(String.self, forKey: .serviceName)
        mtu = try c.decodeIfPresent(Int.self, forKey: .mtu)
    }
}

extension Notification.Name {
    static let mtuAutoDetected = Notification.Name("VpnRouterMac.mtuAutoDetected")
}
