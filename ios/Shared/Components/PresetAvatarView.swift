import GuaCore
import SwiftUI

/// 36 套多元预设头像（由构建期将 shared/avatars/avatar_N.svg 同步为矢量 Asset Catalog 资产）。
public struct PresetAvatarView: View {
    public let avatarId: Int
    public let size: CGFloat

    public init(avatarId: Int, size: CGFloat) {
        self.avatarId = avatarId
        self.size = size
    }

    public var body: some View {
        let info = PresetAvatarCatalog.byId(avatarId)
        ZStack {
            Circle()
                .fill(Color(hex: info.bgHex))
            Image("avatar_\(info.id)")
                .resizable()
                .scaledToFill()
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityLabel(info.label)
    }
}
