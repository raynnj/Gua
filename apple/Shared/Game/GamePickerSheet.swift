import GuaCore
import SwiftUI

/// 外层房间右侧悬浮小游戏胶囊（无活跃对局时完全不展示）。
public struct FloatingGameCapsuleView: View {
    public let tables: [ActiveGameTable]
    public let onTap: () -> Void

    public init(tables: [ActiveGameTable], onTap: @escaping () -> Void) {
        self.tables = tables
        self.onTap = onTap
    }

    public var body: some View {
        if !tables.isEmpty {
            Button(action: onTap) {
                HStack(spacing: 5) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xC4B5FD))
                    Text(labelText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xEDE9FE))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(hex: 0x1E1B4B).opacity(0.92))
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(GuaColors.accentEnd.opacity(0.55), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var labelText: String {
        if tables.count == 1, let first = tables.first {
            return "\(first.gameName) \(first.players.count)/\(first.maxPlayers)"
        }
        return "\(tables.count) 桌进行中"
    }
}

/// 跨端共享「小游戏」选择弹窗：上方展示当前房间所有进行中的活跃桌，下方展示可新开的本地小游戏列表。
public struct GamePickerSheetView: View {
    public let activeTables: [ActiveGameTable]
    public let catalog: [GameManifestEntry]
    public let onJoinTable: (ActiveGameTable) -> Void
    public let onCreateGame: (GameManifestEntry) -> Void
    public let onDismiss: () -> Void

    public init(
        activeTables: [ActiveGameTable],
        catalog: [GameManifestEntry],
        onJoinTable: @escaping (ActiveGameTable) -> Void,
        onCreateGame: @escaping (GameManifestEntry) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.activeTables = activeTables
        self.catalog = catalog
        self.onJoinTable = onJoinTable
        self.onCreateGame = onCreateGame
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(GuaColors.accentEnd)
                    Text("小游戏")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(GuaColors.textPrimary)
                }
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Rectangle().fill(GuaColors.border).frame(height: 0.5)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    if !activeTables.isEmpty {
                        Text("房间进行中（\(activeTables.count) 桌）")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xC4B5FD))

                        VStack(spacing: 10) {
                            ForEach(activeTables) { table in
                                activeTableRow(table)
                            }
                        }
                    }

                    Text("开一局新游戏")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                        .padding(.top, activeTables.isEmpty ? 0 : 4)

                    if catalog.isEmpty {
                        Text("暂无可用小游戏")
                            .font(.system(size: 13))
                            .foregroundStyle(GuaColors.textSecondary)
                            .padding(.vertical, 12)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(catalog) { game in
                                gameCatalogCard(game)
                            }
                        }
                    }
                }
                .padding(18)
            }
        }
        .background(GuaColors.surface)
    }

    private func activeTableRow(_ table: ActiveGameTable) -> some View {
        let phaseLabel: String = {
            switch table.phase {
            case GamePhases.lobby: return "等待开始"
            case GamePhases.playing: return "对局中"
            default: return "本局已结束"
            }
        }()
        let specSuffix = table.spectatorCount > 0 ? " · \(table.spectatorCount)人观战" : ""

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(table.gameName) · \(table.players.count)/\(table.maxPlayers)人")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)
                Text("\(phaseLabel)\(specSuffix)")
                    .font(.system(size: 12))
                    .foregroundStyle(GuaColors.textSecondary)
            }
            Spacer()
            Button {
                onJoinTable(table)
            } label: {
                Text(table.canJoinAsPlayer ? "加入" : "观战")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(table.canJoinAsPlayer ? GuaColors.accentEnd : GuaColors.elevated)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color(hex: 0x181C2B))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(GuaColors.accentEnd.opacity(0.35), lineWidth: 1)
        )
    }

    private func gameCatalogCard(_ game: GameManifestEntry) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(GuaColors.accentEnd.opacity(0.18))
                    .frame(width: 46, height: 46)
                Image(systemName: "die.face.5.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color(hex: 0xC4B5FD))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("\(game.name)（\(game.minPlayers)~\(game.maxPlayers)人）")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)
                Text(game.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(GuaColors.textSecondary)
                    .lineLimit(2)
            }
            Spacer()
            Button {
                onCreateGame(game)
            } label: {
                Text("开桌")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(GuaColors.accentGradient)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(GuaColors.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(GuaColors.border, lineWidth: 1)
        )
    }
}
