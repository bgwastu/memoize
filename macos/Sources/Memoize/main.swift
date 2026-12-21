import AppKit

// Old scripts must not accidentally start the real app or access the user's store.
if CommandLine.arguments.contains("--smoke-test") {
    FileHandle.standardError.write(Data("Use macos/Scripts/test.sh for headless checks.\n".utf8))
    exit(64)
}
let application = NSApplication.shared
let controller = AppController()
application.delegate = controller
application.run()
