import SwiftUI
import UIKit

/// 主屏及设置弹层在不同窗口几何下的自适应排版参数（iPhone、iPhone Duo、iPad 横竖屏、分屏与台前调度）。
struct HomeLayout: Equatable {
    let usesTwoColumns: Bool
    /// 宽且高的大屏窗口（iPad 全屏横竖屏等）：放大拨盘并在内容可放下时视觉居中。
    let isSpacious: Bool
    let dialDiameter: CGFloat
    let horizontalPadding: CGFloat
    let columnSpacing: CGFloat
    let maxContentWidth: CGFloat
    let rightColumnTopPadding: CGFloat
    let backgroundGlowHeight: CGFloat

    /// 设置页在此宽度及以上采用 iPad 侧栏 + 详情双栏布局；窄分屏或 iPhone 退回单栏。
    static let splitSettingsMinWidth: CGFloat = 680
    /// 文本型全屏或弹层（数据使用说明等）的舒适阅读栏宽。
    static let readableSheetMaxWidth: CGFloat = 640
    /// 表单型弹层（登录等）的舒适最大宽度。
    static let compactFormMaxWidth: CGFloat = 520

    static func usesSplitSettings(
        sheetWidth: CGFloat, horizontalSizeClass: UserInterfaceSizeClass?, isPad: Bool
    ) -> Bool {
        isPad && horizontalSizeClass == .regular && sheetWidth >= splitSettingsMinWidth
    }

    static func resolve(size: CGSize) -> HomeLayout {
        let width = max(0, size.width)
        let height = max(0, size.height)
        // 13" iPad 竖屏（≥900）和横屏 / iPhone 横屏 / Duo 展开（≥700 且接近方形或横向）用双栏；
        // iPad mini / 11" 竖屏（744~834 宽、高远大于宽）与窄分屏用居中单栏，避免顶部拥挤、底部大面积留白。
        let usesTwoColumns = width >= 900 || (width >= 700 && width >= height * 0.9)
        let isSpacious = width >= 700 && height >= 700

        let dialDiameter: CGFloat
        if isSpacious {
            dialDiameter = usesTwoColumns
                ? min(268, max(210, height * 0.31))
                : min(256, max(204, height * 0.23))
        } else if usesTwoColumns {
            dialDiameter = min(240, max(170, height * 0.36))
        } else {
            dialDiameter = min(216, max(160, height * 0.26))
        }

        let horizontalPadding: CGFloat
        if isSpacious {
            horizontalPadding = 36
        } else if usesTwoColumns {
            horizontalPadding = 32
        } else {
            horizontalPadding = 20
        }

        let columnSpacing: CGFloat = width >= 960 ? 44 : 32
        let maxContentWidth: CGFloat
        if usesTwoColumns {
            maxContentWidth = 1060
        } else if isSpacious {
            maxContentWidth = 580
        } else {
            maxContentWidth = 560
        }

        let rightColumnTopPadding: CGFloat
        if !usesTwoColumns {
            rightColumnTopPadding = 0
        } else if isSpacious {
            rightColumnTopPadding = 34
        } else {
            rightColumnTopPadding = 26
        }

        let backgroundGlowHeight = max(460, height * 0.55)

        return HomeLayout(
            usesTwoColumns: usesTwoColumns,
            isSpacious: isSpacious,
            dialDiameter: dialDiameter,
            horizontalPadding: horizontalPadding,
            columnSpacing: columnSpacing,
            maxContentWidth: maxContentWidth,
            rightColumnTopPadding: rightColumnTopPadding,
            backgroundGlowHeight: backgroundGlowHeight
        )
    }
}

/// 按当前设备形态（iPhone / iPad）区分面向用户的平台文案与图标，避免在 iPad 上出现「手机」「灵动岛」等不贴切说法。
enum MobileDeviceCopy {
    @MainActor
    static var isCurrentDevicePad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    static func systemName(isPad: Bool) -> String {
        isPad ? "iPadOS" : "iOS"
    }

    static func liveActivityToggleTitle(isChinese: Bool, isPad: Bool) -> String {
        if isPad {
            return isChinese ? "在锁屏显示实时活动" : "Show Live Activity on Lock Screen"
        }
        return isChinese ? "在灵动岛和锁屏显示" : "Show in Dynamic Island and Lock Screen"
    }

    static func keychainStorageNote(isChinese: Bool, isPad: Bool) -> String {
        if isPad {
            return isChinese
                ? "账号和密码只保存在这台 iPad 的钥匙串里。"
                : "Your account stays in this iPad's Keychain."
        }
        return isChinese
            ? "账号和密码只保存在这台手机的钥匙串里。"
            : "Your account stays in this iPhone's Keychain."
    }

    static func unlockDeviceToSaveError(isChinese: Bool, isPad: Bool) -> String {
        if isPad {
            return isChinese
                ? "没能保存。请解锁这台 iPad 后再试一次。"
                : "Couldn't save. Unlock this iPad and try again."
        }
        return isChinese
            ? "没能保存。请解锁手机后再试一次。"
            : "Couldn't save. Unlock the iPhone and try again."
    }

    static func tailscaleHomeSignInNote(isChinese: Bool, isPad: Bool) -> String {
        if isPad {
            return isChinese
                ? "这是 XDial 内置线路的独立授权，和这台 iPad 上的 Tailscale App 不共用。授权一次后会自动继续连接。"
                : "This authorizes XDial's built-in route separately from the Tailscale app. After a one-time sign-in, XDial continues connecting."
        }
        return isChinese
            ? "这是 XDial 内置线路的独立授权，和手机上的 Tailscale App 不共用。授权一次后会自动继续连接。"
            : "This authorizes XDial's built-in route separately from the Tailscale app. After a one-time sign-in, XDial continues connecting."
    }

    static func tailscaleSignOutMessage(isChinese: Bool, isPad: Bool) -> String {
        if isPad {
            return isChinese
                ? "只会退出 XDial 内的这条线路，不影响这台 iPad 上的 Tailscale App 或其他线路。"
                : "This signs out only this XDial line. It does not affect the Tailscale app or other lines."
        }
        return isChinese
            ? "只会退出 XDial 内的这条线路，不影响手机上的 Tailscale App 或其他线路。"
            : "This signs out only this XDial line. It does not affect the Tailscale app or other lines."
    }

    static func connectionFooter(isChinese: Bool, isPad: Bool) -> String {
        let os = systemName(isPad: isPad)
        return isChinese
            ? "打开 XDial 时连接一次；手动断开后，切到后台再回来不会重新连接。开启「换网络后自动连回」后，首次连接遇到断网或超时，\(os) 也会在网络恢复时按需重连。手动断开会取消。"
            : "XDial connects once when it opens; after a manual disconnect, returning to it does not reconnect. With network-change reconnect enabled, \(os) also retries on demand after an initial network failure. Disconnect manually to cancel."
    }

    static func removeSystemProfileMessage(isChinese: Bool, isPad: Bool) -> String {
        let os = systemName(isPad: isPad)
        return isChinese
            ? "下次连接时系统会再问一次是否允许添加。XDial 里的配置和账号不受影响。"
            : "\(os) will ask for permission again on the next connection. Your XDial configuration and account are kept."
    }

    static func storageSectionSymbol(isPad: Bool) -> String {
        isPad ? "ipad" : "iphone"
    }
}

/// 卡片操作按钮的自动换行容器：宽屏单行排布，iPad 窄侧拉（Slide Over）或大字号下自动折行，避免裁切。
struct WrappingActionRow: Layout {
    var horizontalSpacing: CGFloat = 10
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if lineWidth > 0, lineWidth + horizontalSpacing + size.width > maxWidth {
                totalWidth = max(totalWidth, lineWidth)
                totalHeight += lineHeight + verticalSpacing
                lineWidth = size.width
                lineHeight = size.height
            } else {
                lineWidth = lineWidth == 0 ? size.width : lineWidth + horizontalSpacing + size.width
                lineHeight = max(lineHeight, size.height)
            }
        }
        totalWidth = max(totalWidth, lineWidth)
        totalHeight += lineHeight
        return CGSize(width: totalWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX + 0.5 {
                x = bounds.minX
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
