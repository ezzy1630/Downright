@testable import DownrightApp

extension CommandPaletteModel {
    /// The commands in the list the palette shows, in order.
    var listedCommands: [Command] {
        quickResults.compactMap { result in
            if case .command(let command) = result.action { command } else { nil }
        }
    }
}
