import Testing
import Foundation

/// The web image is built from the files its Dockerfile copies. SwiftPM loads every target Package.swift declares, so leaving
/// the test folder out breaks the build even though the image only builds the command-line tool.
@Suite struct ImageBuildTests {
    @Test func theDockerfileCopiesWhatThePackageDeclares() throws {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { repo.deleteLastPathComponent() }
        let dockerfile = try String(contentsOf: repo.appendingPathComponent("Dockerfile"), encoding: .utf8)
        for line in ["COPY Package.swift ./", "COPY Sources ./Sources", "COPY Tests ./Tests"] {
            #expect(dockerfile.contains("\n" + line + "\n"), "\(line)")
        }
    }
}
