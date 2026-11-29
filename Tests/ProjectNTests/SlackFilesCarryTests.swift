import Foundation
import Testing
@testable import ProjectN

struct SlackFilesCarryTests {
    @Test func delegatingToAnotherProjectCopiesSlackAttachments() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("carry-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let pm = Project(name: "Coordinación", path: base.appendingPathComponent("coord").path)
        let site = Project(name: "Sitio", path: base.appendingPathComponent("NUEVO sitio").path)
        let srcDir = URL(fileURLWithPath: pm.path).appendingPathComponent(".slack-files/179.5")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: site.path, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: srcDir.appendingPathComponent("captura de pantalla.png"))

        let old = srcDir.appendingPathComponent("captura de pantalla.png").path
        let text = "Mira \(old) y repite:\n- \(old) (image/png)\nOtro: \(pm.path)/.slack-files/179.5/missing.png"
        let out = SlackFiles.carry(text, from: pm, to: site)

        let new = URL(fileURLWithPath: site.path).appendingPathComponent(".slack-files/179.5/captura de pantalla.png").path
        #expect(fm.fileExists(atPath: new))
        #expect(fm.fileExists(atPath: URL(fileURLWithPath: site.path).appendingPathComponent(".slack-files/.gitignore").path))
        #expect(out == "Mira \(new) y repite:\n- \(new) (image/png)\nOtro: \(pm.path)/.slack-files/179.5/missing.png")
        #expect(SlackFiles.carry(text, from: pm, to: pm) == text)
    }
}
