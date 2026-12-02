//
//  Init.swift
//  anbcon
//
//  Created by SITIS on 12/1/26.
//

import Carbon
import Dispatch
import Foundation
import os

enum NotesAutomation {
    static let successMessage = "Apple Notes Automation access is available."
    private static let bundleID = "com.apple.Notes"

    enum AccessError: LocalizedError {
        case invalidTarget
        case targetUnavailable
        case notPermitted
        case consentRequired
        case requestFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidTarget:
                "Could not create an Apple Events address for com.apple.Notes."
            case .targetUnavailable:
                "Apple Notes is not available to this process (-600). Open Notes in the same macOS session, then retry the access request."
            case .notPermitted:
                "Apple Notes access is not allowed (-1743). If a Notes switch is listed for the requesting app in System Settings > Privacy & Security > Automation, enable it there."
            case .consentRequired:
                "Apple Notes Automation still requires user consent (-1744). Run the access request from a graphical macOS session where you can respond to the system dialog."
            case .requestFailed(let status):
                "Could not request Apple Notes Automation access: AEDeterminePermissionToAutomateTarget returned \(status)."
            }
        }
    }

    static func requestAccess() throws {
        try NotesClient().verifyAutomationAccess()
    }

    static func ensureAccess() throws {
        var status = try permissionStatus(askUser: false)
        if status == OSStatus(procNotFound) {
            try openNotesInBackground()
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            repeat {
                status = try permissionStatus(askUser: false)
                if status != OSStatus(procNotFound) { break }
                Thread.sleep(forTimeInterval: 0.1)
            } while ProcessInfo.processInfo.systemUptime < deadline
        }
        if status == OSStatus(errAEEventWouldRequireUserConsent) {
            status = try permissionStatus(askUser: true)
        }
        switch status {
        case OSStatus(noErr): return
        case OSStatus(procNotFound): throw AccessError.targetUnavailable
        case OSStatus(errAEEventNotPermitted): throw AccessError.notPermitted
        case OSStatus(errAEEventWouldRequireUserConsent): throw AccessError.consentRequired
        default: throw AccessError.requestFailed(status)
        }
    }

    private static func permissionStatus(askUser: Bool) throws -> OSStatus {
        let finished = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<OSStatus?>(initialState: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { finished.signal() }
            let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
            let status = withExtendedLifetime(target) {
                target.aeDesc.map { AEDeterminePermissionToAutomateTarget($0, typeWildCard, typeWildCard, askUser) }
            }
            result.withLock { $0 = status }
        }
        finished.wait()
        guard let status = result.withLock({ $0 }) else { throw AccessError.invalidTarget }
        return status
    }

    private static func openNotesInBackground() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-j", "-b", bundleID]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AccessError.targetUnavailable
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AccessError.targetUnavailable }
    }
}
