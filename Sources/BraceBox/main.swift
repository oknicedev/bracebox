import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())

if let first = arguments.first, CLI.commands.contains(first) {
    exit(CLI.run(arguments))
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    _ = BraceDocumentController()   // the first one made becomes NSDocumentController.shared
    application.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
