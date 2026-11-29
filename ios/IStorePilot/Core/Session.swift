import Foundation
import CryptoKit
import Security

/// 连接会话：路由器地址 + 令牌。
///
/// 令牌是 Agent 用 HMAC 自签的（有效期 7 天），本地只存 token 和过期时间，
/// 不保存密码 —— 和安卓端 `core/Session.java` 完全同一套规则。
enum Session {

    static let defaultBase = "http://192.168.100.1:8443"

    private static let kBase = "istore.base"
    private static let kToken = "istore.token"
    private static let kExpires = "istore.expires"
    private static let kUser = "istore.user"

    private static var d: UserDefaults { .standard }

    static var base: String {
        get {
            let v = d.string(forKey: kBase) ?? ""
            return v.isEmpty ? defaultBase : v
        }
        set { d.set(normalize(newValue), forKey: kBase) }
    }

    static var token: String { d.string(forKey: kToken) ?? "" }

    static var expiresAt: Double { d.double(forKey: kExpires) }

    static var user: String { d.string(forKey: kUser) ?? "" }

    static var isLoggedIn: Bool {
        !token.isEmpty && (expiresAt <= 0 || expiresAt > Date().timeIntervalSince1970)
    }

    static func save(token: String, expires: Double, user: String) {
        d.set(token, forKey: kToken)
        d.set(expires, forKey: kExpires)
        d.set(user, forKey: kUser)
    }

    static func logout() {
        d.removeObject(forKey: kToken)
        d.removeObject(forKey: kExpires)
    }

    /// 不含协议的主机地址，拿来当输入框的占位符。三端展示的是同一个串。
    static var defaultHost: String {
        defaultBase.replacingOccurrences(of: "http://", with: "")
                   .replacingOccurrences(of: "https://", with: "")
    }

    /// 补协议、补默认端口、去尾斜杠、去多余空白。
    ///
    /// 用户输入什么都认：`192.168.100.1` / `192.168.100.1:8443` /
    /// `http://192.168.100.1:8443` / `https://nas.lan`。
    /// 不写协议就补 http://（Agent 本身就是明文），不写端口补 8443 ——
    /// 这一条和安卓 `Session.normalize` 完全一致，鸿蒙也照抄了一份。
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return defaultBase }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }

        // 没写端口时补 8443：`http://192.168.100.1` 直接连会打到 80 端口上，
        // 那儿是 LuCI，不是 Agent
        if let r = s.range(of: "://") {
            let rest = String(s[r.upperBound...])
            if !rest.contains(":") && !rest.contains("/") {
                s += ":8443"
            }
        }
        return s
    }
}

/// 加密连接（HTTPS）。
///
/// 和 Android 的 `Tls.java`、鸿蒙的 `Tls.ets` 同一套规则：路由器用自签证书，
/// 客户端只信任拿到的那一张，别的证书一律握手失败。
///
/// iOS 的钩子在 `URLSessionDelegate.urlSession(_:didReceive challenge:)`，
/// 比鸿蒙方便（不需要落盘证书），比 Android 稍微绕一点（要自己建 session）。
enum Tls {

    private static let kOn = "tls.on"
    private static let kFp = "tls.fp"
    private static let kPort = "tls.port"

    private static var d: UserDefaults { .standard }

    static var enabled: Bool { d.bool(forKey: kOn) && !fingerprint.isEmpty }

    static var fingerprint: String { d.string(forKey: kFp) ?? "" }

    static var port: Int {
        let v = d.integer(forKey: kPort)
        return v > 0 ? v : 8444
    }

    /// http://host:8443 → https://host:8444；已经是 https 就只换端口
    static func encryptBase(_ base: String) -> String {
        var b = base.trimmingCharacters(in: .whitespaces)
        if b.hasPrefix("https://") {
            b = String(b.dropFirst(8))
        } else if b.hasPrefix("http://") {
            b = String(b.dropFirst(7))
        }
        if let slash = b.firstIndex(of: "/") {
            b = String(b[b.startIndex..<slash])
        }
        if let colon = b.lastIndex(of: ":"), !b.hasSuffix("]") {
            b = String(b[b.startIndex..<colon])
        }
        return "https://\(b):\(port)"
    }

    static func save(fingerprint fp: String, port p: Int) {
        d.set(true, forKey: kOn)
        d.set(fp, forKey: kFp)
        d.set(p > 0 ? p : 8444, forKey: kPort)
    }

    static func off() {
        d.set(false, forKey: kOn)
    }

    /// 当前请求该用的 base
    static func base(for raw: String) -> String {
        enabled ? encryptBase(raw) : raw
    }
}

/// 只认指纹的 URLSession 委托。
///
/// 不用「全部信任」：那样中间人可以随插随用，加密就成了摆设。
final class PinDelegate: NSObject, URLSessionDelegate {

    private let want: String

    init(fingerprint: String) {
        want = fingerprint.uppercased()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition,
                                                  URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod
                == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let cert = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(cert) as Data
        let digest = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        if digest == want {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            // 指纹变了说明证书换了（或者有人在中间），宁可失败也不放行
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

