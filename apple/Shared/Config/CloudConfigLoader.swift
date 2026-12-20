import Foundation
import GuaCore

/// 运行期通过构建脚本注入的 CloudConfig（脚本会从本地未追踪配置或 CI Secrets 生成 CloudConfig.generated.swift）。
public enum CloudConfigLoader {
    public static func load() -> CloudConfig {
        GeneratedCloudConfig.current
    }
}
