import Foundation

/// App Group 和隧道扩展的 bundle id。三个 target 的 Info.plist 都写着同一组值，
/// 由 project.yml 里的 XDIAL_BUNDLE_ID / XDIAL_APP_GROUP 决定；换一个开发者团队打包时
/// 只需要在命令行用 xcconfig 覆盖这几个设置，不用改代码。
enum XDialIdentity {
    static let appGroup = value(
        forInfoKey: "XDialAppGroupIdentifier",
        default: "group.com.xd.xdial.ios"
    )
    static let tunnelBundleIdentifier = value(
        forInfoKey: "XDialTunnelBundleIdentifier",
        default: "com.xd.xdial.ios.tunnel"
    )

    /// App Group 共享容器里当前平台可写的目录。
    ///
    /// iOS 允许直接在 App Group 根目录创建文件和子目录；tvOS 真机沙盒禁止写入
    /// App Group 根目录（`mkdir` 会触发 `operation not permitted`），只有系统
    /// 自动建立的 `Library/Caches` 可由宿主 App 和 Packet Tunnel 扩展共享读写。
    static func sharedWritableContainerURL(
        appGroup: String = Self.appGroup,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let root = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
        ) else {
            return nil
        }
        return writableContainerURL(from: root)
    }

    static func writableContainerURL(
        from containerRoot: URL,
        isTVOS: Bool = defaultIsTVOS
    ) -> URL {
        guard isTVOS else { return containerRoot }
        return containerRoot.appendingPathComponent("Library/Caches", isDirectory: true)
    }

    private static var defaultIsTVOS: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }

    private static func value(forInfoKey key: String, default fallback: String) -> String {
        let configured = Bundle.main.object(forInfoDictionaryKey: key) as? String
        let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 没被替换的 $(…) 说明这个 target 没有配置，退回默认值。
        return trimmed.isEmpty || trimmed.contains("$(") ? fallback : trimmed
    }
}
