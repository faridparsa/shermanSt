import Foundation
import ShermanStCore

func runTerminalEnvironmentPolicyChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let clean = try! TerminalChildEnvironment(
        homeDirectory: "/Users/tester",
        temporaryDirectory: "/private/tmp/shermanst-operation-001",
        workingDirectory: "/Volumes/Work",
        startupMode: .clean
    )
    check(clean.entries == [
        "HOME=/Users/tester",
        "LANG=C",
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        "PWD=/Volumes/Work",
        "TMPDIR=/private/tmp/shermanst-operation-001"
    ], "child envp is exact, deterministic, and excludes inherited extras")
    check(!clean.entries.contains { $0.hasPrefix("\(AdminCLIProtocol.adminSocketEnvironmentKey)=") },
          "admin socket path variable is never included in terminal child environment")
    check(clean.startupMode == .clean, "clean startup mode is retained as operation metadata")
    check((try? clean.arguments(for: "pwd")) == ["-f", "-c", "pwd"],
          "clean startup mode explicitly disables user Zsh startup files")
    check(TerminalChildEnvironment.shellExecutable == "/bin/zsh",
          "child shell is the selected absolute Zsh executable")

    let userStartup = try! TerminalChildEnvironment(
        homeDirectory: "/Users/tester",
        temporaryDirectory: "/private/tmp/shermanst-operation-002",
        workingDirectory: "/Users/tester/Projects",
        startupMode: .userZshEnvironment
    )
    check(userStartup.entries == [
        "HOME=/Users/tester",
        "LANG=C",
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        "PWD=/Users/tester/Projects",
        "TMPDIR=/private/tmp/shermanst-operation-002"
    ], "user-startup mode retains the same minimal initial environment")
    check((try? userStartup.arguments(for: "date")) == ["-c", "date"],
          "explicit user-startup mode omits -f and reads the user's .zshenv")
    check(userStartup.startupMode == .userZshEnvironment,
          "user-startup mode is retained for future operation/result risk marking")

    let canonicalPrivateVarPath = try? TerminalChildEnvironment(
        homeDirectory: "/private/var/folders/test/Home",
        temporaryDirectory: "/private/var/folders/test/T/shermanst-operation",
        workingDirectory: "/private/var/folders/test/Home/Projects",
        startupMode: .clean
    )
    check(canonicalPrivateVarPath?.entries.contains("HOME=/private/var/folders/test/Home") == true,
          "canonical /private/var paths are preserved without Foundation alias normalization")

    do {
        _ = try TerminalChildEnvironment(
            homeDirectory: "/Users//tester",
            temporaryDirectory: "/private/tmp/job",
            workingDirectory: "/Volumes/Work",
            startupMode: .clean
        )
        check(false, "repeated path separators are rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidHomeDirectory,
              "repeated path separators are rejected with a typed error")
    }

    do {
        _ = try clean.arguments(for: "")
        check(false, "empty command is rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidCommand,
              "empty command is rejected with a typed error")
    }

    do {
        _ = try clean.arguments(for: "pwd\0ignored")
        check(false, "NUL-containing command is rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidCommand,
              "NUL-containing command is rejected with a typed error")
    }

    do {
        _ = try TerminalChildEnvironment(
            homeDirectory: "Users/tester",
            temporaryDirectory: "/private/tmp/job",
            workingDirectory: "/Volumes/Work",
            startupMode: .clean
        )
        check(false, "relative HOME is rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidHomeDirectory,
              "relative HOME is rejected with a typed error")
    }

    do {
        _ = try TerminalChildEnvironment(
            homeDirectory: "/Users/tester",
            temporaryDirectory: "/private/tmp/../outside",
            workingDirectory: "/Volumes/Work",
            startupMode: .clean
        )
        check(false, "noncanonical TMPDIR is rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidTemporaryDirectory,
              "noncanonical TMPDIR is rejected with a typed error")
    }

    do {
        _ = try TerminalChildEnvironment(
            homeDirectory: "/Users/tester",
            temporaryDirectory: "/private/tmp/job",
            workingDirectory: "/Volumes/Work\nInjected=1",
            startupMode: .clean
        )
        check(false, "working directory with a line break is rejected")
    } catch {
        check(error as? TerminalChildEnvironmentError == .invalidWorkingDirectory,
              "working directory with control characters is rejected")
    }

    return checks
}
