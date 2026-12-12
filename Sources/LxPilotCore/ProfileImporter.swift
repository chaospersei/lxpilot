import Foundation

// MARK: - Import

package struct SubscriptionInfo {
    package var upload: Int64?
    package var download: Int64?
    package var total: Int64?
    package var expire: Date?
    package var title: String?

    package init(upload: Int64? = nil, download: Int64? = nil, total: Int64? = nil, expire: Date? = nil, title: String? = nil) {
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
        self.title = title
    }
}

package enum ProfileImporter {
    package struct Converted {
        package let config: Data
        package let nodeCount: Int
    }

    /// Accepts a sing-box JSON config, a WireGuard / AmneziaWG `.conf`, an Amnezia `vpn://` link,
    /// or a (possibly base64) list of share links. `name` becomes the tag of a node that has none.
    package static func convert(_ text: String, testURL: String, name: String? = nil) throws -> Converted {
        let json = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.json5Allowed])
        if let object = json as? JSON,
           object["outbounds"] != nil || object["endpoints"] != nil || object["inbounds"] != nil {
            return Converted(config: try ConfigBuilder.serialize(object), nodeCount: ConfigBuilder.nodeCount(object))
        }
        var nodes: [JSON] = []
        if let json {
            let list = (json as? [JSON]) ?? (json as? JSON).map { [$0] } ?? []
            nodes = try standaloneNodes(list)
        } else if AmneziaLink.isLink(text) {
            let export = try AmneziaLink.decode(text)
            nodes = [try WireGuardConf.endpoint(from: export.conf, name: name ?? export.name, fallbackEndpoint: export.endpoint)]
        } else if WireGuardConf.looksLikeConf(text) {
            nodes = [try WireGuardConf.endpoint(from: text, name: name)]
        } else {
            nodes = ShareLinks.parseAll(text)
        }
        guard !nodes.isEmpty else {
            throw AppError(tr("Не удалось распознать профиль: ожидается конфиг sing-box (JSON), конфиг AmneziaWG / WireGuard (.conf), ссылка vpn:// из Amnezia или список ссылок vless:// / trojan:// / ss:// / hysteria2://."))
        }
        let config = ConfigBuilder.template(nodes: nodes, testURL: testURL)
        return Converted(config: try ConfigBuilder.serialize(config), nodeCount: nodes.count)
    }

    /// A single node or a JSON array from a subscription. Never silently rename an explicit
    /// tag: another node may refer to it in detour.
    private static func standaloneNodes(_ list: [JSON]) throws -> [JSON] {
        let outbounds: Set<String> = ["vless", "trojan", "shadowsocks", "hysteria2", "vmess", "tuic",
                                      "http", "socks", "ssh", "anytls", "masque", "trusttunnel"]
        var used = ShareLinks.reservedTags
        for node in list {
            if let tag = node["tag"] as? String, !tag.isEmpty, !used.insert(tag).inserted {
                throw AppError(tr("Имя узла повторяется или занято шаблоном. Измените поле tag."))
            }
        }
        return try list.enumerated().map { index, node in
            guard let type = node["type"] as? String,
                  ConfigBuilder.endpointTypes.contains(type) || outbounds.contains(type) else {
                throw AppError(tr("Неизвестный тип узла в JSON, позиция \(index + 1)."))
            }
            if let tag = node["tag"] as? String, !tag.isEmpty { return node }
            var result = node
            var number = index + 1
            while !used.insert("\(type)-\(number)").inserted { number += 1 }
            result["tag"] = "\(type)-\(number)"
            return result
        }
    }

    package static func fetch(_ urlString: String) async throws -> (text: String, info: SubscriptionInfo) {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil else {
            throw AppError(tr("Некорректный URL подписки."))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("sing-box LxPilot", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AppError(tr("Сервер подписки ответил ошибкой (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))."))
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppError(tr("Ответ подписки не является текстом в UTF-8."))
        }

        var info = SubscriptionInfo()
        if let header = http.value(forHTTPHeaderField: "subscription-userinfo") {
            for part in header.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, let number = Int64(pair[1]) else { continue }
                switch pair[0].lowercased() {
                case "upload": info.upload = number
                case "download": info.download = number
                case "total": info.total = number
                case "expire": if number > 0 { info.expire = Date(timeIntervalSince1970: TimeInterval(number)) }
                default: break
                }
            }
        }
        if let title = http.value(forHTTPHeaderField: "profile-title"), !title.isEmpty {
            if title.lowercased().hasPrefix("base64:") {
                info.title = ShareLinks.decodeBase64(String(title.dropFirst(7)))
            } else {
                info.title = title.removingPercentEncoding ?? title
            }
        }
        return (text, info)
    }
}
