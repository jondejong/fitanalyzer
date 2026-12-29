import SwiftUI
import UniformTypeIdentifiers

/// A FIT file about to be saved from the export panel.
struct FitFile: FileDocument {
    static let readableContentTypes: [UTType] = [.fit]

    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
