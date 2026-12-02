import Testing
@testable import sand

struct SandVersionTests {
    @Test(arguments: [
        ("/opt/homebrew/Cellar/sand/1.5.2/bin/sand", "1.5.2"),
        ("/usr/local/Cellar/sand/1.5.2_1/bin/sand", "1.5.2_1"),
        ("/opt/homebrew/Cellar/sand/HEAD-f40bed8/bin/sand", "HEAD-f40bed8")
    ])
    func versionFromCellarPath(path: String, expected: String) {
        #expect(SandVersion.fromExecutablePath(path) == expected)
    }

    @Test(arguments: [
        "/Users/me/homebrew-sand/.build/debug/sand",
        "/opt/homebrew/Cellar/tart/2.40.1/bin/tart",
        "/opt/homebrew/Cellar/sand"
    ])
    func noVersionOutsideSandCellar(path: String) {
        #expect(SandVersion.fromExecutablePath(path) == nil)
    }

    @Test func tartVersionRunsTartVersionFlag() async throws {
        let runner = MockProcessRunner()
        runner.results = [ProcessResult(stdout: "2.40.1\n", stderr: "", exitCode: 0)]
        let version = try await makeTart(runner).version()
        #expect(version == "2.40.1")
        #expect(runner.calls.first == .init(executable: "tart", arguments: ["--version"], wait: true))
    }
}
