import Foundation
import CFNetwork
import GitCore

enum SystemProxyReader {
    static func install() {
        GitRuntimePreferences.setSystemProxyReader { current() }
    }

    static func current() -> SystemProxySettings? {
        guard let dictionary = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return nil }
        return parse(dictionary)
    }

    static func parse(_ dictionary: [String: Any]) -> SystemProxySettings? {
        func endpoint(enableKey: CFString, hostKey: CFString, portKey: CFString) -> (String, Int)? {
            guard (dictionary[enableKey as String] as? NSNumber)?.intValue == 1,
                  let rawHost = dictionary[hostKey as String] as? String else { return nil }
            let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty,
                  let port = (dictionary[portKey as String] as? NSNumber)?.intValue,
                  (1...65535).contains(port) else { return nil }
            return (host, port)
        }
        let http = endpoint(enableKey: kCFNetworkProxiesHTTPEnable, hostKey: kCFNetworkProxiesHTTPProxy, portKey: kCFNetworkProxiesHTTPPort)
        let https = endpoint(enableKey: kCFNetworkProxiesHTTPSEnable, hostKey: kCFNetworkProxiesHTTPSProxy, portKey: kCFNetworkProxiesHTTPSPort)
        let socks = endpoint(enableKey: kCFNetworkProxiesSOCKSEnable, hostKey: kCFNetworkProxiesSOCKSProxy, portKey: kCFNetworkProxiesSOCKSPort)
        guard http != nil || https != nil || socks != nil else { return nil }
        let exceptions = (dictionary[kCFNetworkProxiesExceptionsList as String] as? [String]) ?? []
        return SystemProxySettings(
            httpHost: http?.0, httpPort: http?.1,
            httpsHost: https?.0, httpsPort: https?.1,
            socksHost: socks?.0, socksPort: socks?.1,
            exceptions: exceptions
        )
    }
}
