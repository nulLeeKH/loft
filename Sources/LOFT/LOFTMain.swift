import Darwin
import LOFTPlatform

/// One binary, two roles: the menubar app, or the `config-secret` helper that rclone's
/// `--password-command` invokes.
@main
enum LOFTMain {
    static func main() {
        let arguments = CommandLine.arguments
        if ConfigSecretHelper.isHelperInvocation(arguments) {
            exit(ConfigSecretHelper().run(arguments: arguments).rawValue)
        }
        LOFTApp.main()
    }
}
