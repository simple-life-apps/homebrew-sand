import Foundation

enum SandVersion {
    static var current: String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return fromExecutablePath(resolved) ?? "unknown (\(resolved))"
    }

    static func fromExecutablePath(_ path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let cellar = components.lastIndex(of: "Cellar"),
              components.count > cellar + 2,
              components[cellar + 1] == "sand" else {
            return nil
        }
        let version = components[cellar + 2]
        return version.isEmpty ? nil : version
    }
}
