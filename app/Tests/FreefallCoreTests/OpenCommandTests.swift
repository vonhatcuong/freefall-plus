import Foundation
import Testing
@testable import FreefallCore

/// `open "name"`: the line instant commands send for "open Safari" and
/// "open the Downloads folder" (src/freefall/instant.py).
@Suite struct OpenCommandTests {
    @Test func parses() throws {
        #expect(CommandParser.parse("open \"Safari\"")?.command == .open(target: "Safari"))
        #expect(CommandParser.parse("open \"~/Projects\"")?.command == .open(target: "~/Projects"))
        #expect(CommandParser.parse("open \"\"")?.command == nil)
        #expect(CommandParser.parse("Open the app and click Send") == nil)  // prose
        let c = Command.open(target: "Safari")
        #expect(c.verb == "open" && c.isMutating && c.point == nil)
        var held = HeldState()
        #expect(try EventPlanner.plan(c, mapping: nil, held: &held).isEmpty)  // no input events
    }

    let home = "/Homes/me"
    let folders: Set<String> = ["/Homes/me", "/Homes/me/Downloads", "/Homes/me/Desktop", "/Homes/me/Projects", "/Applications"]
    let apps: [String: [String]] = [
        "/Applications": ["Safari.app", "Visual Studio Code.app", "Notes.txt"],
        "/System/Applications": ["System Settings.app", "Notes.app"],
        "/System/Applications/Utilities": ["Terminal.app"],
    ]

    func resolve(_ name: String) -> OpenTarget? {
        OpenTarget.resolve(name, home: home, isFolder: { folders.contains($0) }, list: { apps[$0] ?? [] })
    }

    @Test func resolvesFoldersAndApps() {
        #expect(resolve("downloads") == .folder(path: "/Homes/me/Downloads"))
        #expect(resolve("Desktop") == .folder(path: "/Homes/me/Desktop"))
        #expect(resolve("home") == .folder(path: "/Homes/me"))
        #expect(resolve("applications") == .folder(path: "/Applications"))
        #expect(resolve("~/Projects") == .folder(path: "/Homes/me/Projects"))
        #expect(resolve("~") == .folder(path: "/Homes/me"))
        #expect(resolve("safari") == .app(path: "/Applications/Safari.app"))
        #expect(resolve("visual studio code") == .app(path: "/Applications/Visual Studio Code.app"))
        #expect(resolve("System Settings") == .app(path: "/System/Applications/System Settings.app"))
        #expect(resolve("terminal.app") == .app(path: "/System/Applications/Utilities/Terminal.app"))
        #expect(resolve("Notes") == .app(path: "/System/Applications/Notes.app"))  // never Notes.txt
    }

    @Test func refusesFilesMissingThingsAndTraversal() {
        #expect(resolve("Nonexistent") == nil)
        #expect(resolve("") == nil)
        #expect(resolve("~/Projects/../../../etc") == nil)  // standardized, not a known folder
        #expect(resolve("/etc/passwd") == nil)  // only plain folders, never files
        #expect(resolve("~/Downloads/../Desktop") == .folder(path: "/Homes/me/Desktop"))
        #expect(resolve("Utilities/Terminal") == nil)  // app names have no slash
        #expect(resolve("~someone") == nil)
    }

    @Test func mapsGoogleDriveShortcutBundlesAndWebServiceNamesToDocsURLs() {
        #expect(OpenTarget.googleDriveShortcutURL(bundleIdentifier: "com.google.drivefs.shortcuts.sheets")?.absoluteString
            == "https://docs.google.com/spreadsheets")
        #expect(OpenTarget.googleDriveShortcutURL(bundleIdentifier: "com.google.drivefs.shortcuts.docs")?.absoluteString
            == "https://docs.google.com/document")
        #expect(OpenTarget.googleDriveShortcutURL(bundleIdentifier: "com.google.drivefs.shortcuts.slides")?.absoluteString
            == "https://docs.google.com/presentation")
        #expect(OpenTarget.googleDriveShortcutURL(bundleIdentifier: "com.apple.Safari") == nil)
    }

    @Test func cursorGlideInterpolatesSmoothWaypointsForVisibleMoves() {
        let short = CursorGlide.points(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 106, y: 105))
        #expect(short == [CGPoint(x: 106, y: 105)])

        let long = CursorGlide.points(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 600, y: 400))
        #expect(long.count >= 6 && long.count <= 14)
        #expect(long.last == CGPoint(x: 600, y: 400))
        for i in 1..<long.count {
            #expect(long[i].x > long[i - 1].x)
            #expect(long[i].y > long[i - 1].y)
        }
    }
}
