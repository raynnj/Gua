import AVFoundation
import Foundation
import SwiftUI

#if os(iOS)
import UIKit
public typealias PlatformView = UIView
public typealias PlatformImage = UIImage
#elseif os(macOS)
import AppKit
public typealias PlatformView = NSView
public typealias PlatformImage = NSImage
#endif

public enum PlatformUtils {
    @MainActor
    public static func copyToClipboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        #endif
    }

    @MainActor
    public static func openExternalURL(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }

    public static func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #elseif os(macOS)
        return await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
        #endif
    }

    public static func sweepStaleUploadTempFiles() {
        Task.detached(priority: .background) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("gua_uploads", isDirectory: true)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            ) else {
                return
            }
            for item in items {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

public extension Image {
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #elseif os(macOS)
        self.init(nsImage: platformImage)
        #endif
    }
}
