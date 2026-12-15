import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics

public struct PermissionStatus: Codable, Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let microphone: String // "authorized", "notDetermined", "denied", "restricted"

    public init(screenRecording: Bool, accessibility: Bool, microphone: String) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
    }

    public var allCoreGranted: Bool {
        screenRecording && accessibility && microphone == "authorized"
    }
}

public enum PermissionsManager {
    public static func currentStatus() -> PermissionStatus {
        let screen = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = "authorized"
        case .notDetermined: mic = "notDetermined"
        case .denied: mic = "denied"
        case .restricted: mic = "restricted"
        @unknown default: mic = "unknown"
        }
        return PermissionStatus(
            screenRecording: screen,
            accessibility: ax,
            microphone: mic
        )
    }

    public static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func requestAccessibilityPrompt() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    @MainActor
    public static func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
