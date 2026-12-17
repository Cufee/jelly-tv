import XCTest

/// Drives the app with real Siri Remote presses from a plain-text script, for visual QA on the simulator.
///
/// Set TEST_RUNNER_TL_UI_SCRIPT and TEST_RUNNER_TL_UI_SHOTS for xcodebuild. One command per line:
///
///     launch
///     press down 2        (up, down, left, right, select, menu, playPause)
///     hold select 1.2
///     wait 1.5
///     shot home_focused   (PNG in TL_UI_SHOTS)
///     focus               (appends the focused element to focus.log in the shots directory)
@MainActor
final class RemoteDriver: XCTestCase {
    func testRunScript() throws {
        let env = ProcessInfo.processInfo.environment
        guard let scriptPath = env["TL_UI_SCRIPT"], let directory = env["TL_UI_SHOTS"] else {
            throw XCTSkip("Set the remote script and screenshot directory first.")
        }
        let script = try String(contentsOfFile: scriptPath, encoding: .utf8)
        let shots = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let log = shots.appendingPathComponent("focus.log")
        try? "".write(to: log, atomically: true, encoding: .utf8)

        let app = XCUIApplication()
        let remote = XCUIRemote.shared

        for rawLine in script.split(separator: "\n") {
            let parts = rawLine.split(separator: " ").map(String.init)
            guard let command = parts.first, !command.hasPrefix("#") else { continue }
            let arguments = Array(parts.dropFirst())
            switch command {
            case "launch":
                app.launchArguments = arguments
                app.launch()
            case "press":
                let count = arguments.count > 1 ? Int(arguments[1]) ?? 1 : 1
                for _ in 0..<count {
                    remote.press(try button(arguments.first))
                    Thread.sleep(forTimeInterval: 0.35)
                }
            case "hold":
                remote.press(try button(arguments.first), forDuration: Double(arguments.dropFirst().first ?? "") ?? 1)
            case "activate":
                // Back to the app as from the Home screen, without relaunching it.
                app.activate()
            case "wait":
                Thread.sleep(forTimeInterval: Double(arguments.first ?? "") ?? 1)
            case "shot":
                let name = arguments.first ?? "shot"
                try XCUIScreen.main.screenshot().pngRepresentation
                    .write(to: shots.appendingPathComponent("\(name).png"))
            case "type":
                // Into the focused search field, one call per line, as the remote keyboard enters it.
                let field = app.searchFields.firstMatch
                if field.exists {
                    field.typeText(arguments.joined(separator: " "))
                } else {
                    app.typeText(arguments.joined(separator: " "))
                }
            case "focus", "state":
                // "state" also says whether the app is still in front (4) or Back left it.
                let found = command == "state" ? "app state \(app.state.rawValue), " : ""
                let line = "\(arguments.joined(separator: " ")): \(found)\(Self.focusedDescription(in: app))\n"
                if let handle = try? FileHandle(forWritingTo: log) {
                    handle.seekToEndOfFile()
                    handle.write(Data(line.utf8))
                    try? handle.close()
                }
            default:
                XCTFail("Unknown script command: \(rawLine)")
            }
        }
    }

    private func button(_ name: String?) throws -> XCUIRemote.Button {
        switch name {
        case "up": return .up
        case "down": return .down
        case "left": return .left
        case "right": return .right
        case "select": return .select
        case "menu": return .menu
        case "playPause": return .playPause
        case "home": return .home
        default: throw XCTSkip("Unknown remote button: \(name ?? "nil")")
        }
    }

    static func focusedDescription(in app: XCUIApplication) -> String {
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        guard focused.exists else { return "<nothing focused>" }
        return "\(focused.elementType.rawValue) id=\(focused.identifier) label=\(focused.label)"
    }
}
