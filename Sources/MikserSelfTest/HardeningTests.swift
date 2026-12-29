import Foundation

private func sourceFile(_ path: String) -> String? {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func testControlChannelIsDebugOnly() -> Bool {
    guard let source = sourceFile("Sources/Mikser/AppDelegate.swift") else { return false }
    var conditions: [Bool] = []
    var found = false
    for line in source.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#if ") {
            conditions.append(trimmed == "#if DEBUG")
        } else if trimmed.hasPrefix("#elseif ") {
            guard !conditions.isEmpty else { return false }
            conditions[conditions.count - 1] = trimmed == "#elseif DEBUG"
        } else if trimmed == "#else" {
            guard !conditions.isEmpty else { return false }
            conditions[conditions.count - 1] = false
        } else if trimmed == "#endif" {
            guard !conditions.isEmpty else { return false }
            conditions.removeLast()
        } else if ["ControlChannel", "snapshotHandler", "popoverHandler"].contains(where: line.contains) {
            found = true
            if !conditions.contains(true) { return false }
        }
    }
    return found && conditions.isEmpty
}

private func testBuildSignsWithHardenedRuntime() -> Bool {
    guard let source = sourceFile("scripts/build.sh") else { return false }
    return source.components(separatedBy: .newlines).contains {
        $0.trimmingCharacters(in: .whitespaces).hasPrefix("codesign ") && $0.contains("--sign ") && $0.contains("--options runtime")
    }
}

private func testCertKeyTrustsOnlyCodesign() -> Bool {
    guard let source = sourceFile("scripts/make-cert.sh") else { return false }
    return source.components(separatedBy: "-T ").count == 2 && source.contains("-T /usr/bin/codesign")
}

func hardeningSuite(_ h: Harness) {
    h.suite("Hardening") { h in
        h.check("testControlChannelIsDebugOnly", testControlChannelIsDebugOnly())
        h.check("testBuildSignsWithHardenedRuntime", testBuildSignsWithHardenedRuntime())
        h.check("testCertKeyTrustsOnlyCodesign", testCertKeyTrustsOnlyCodesign())
    }
}
