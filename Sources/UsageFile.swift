import CoreTransferable
import UniformTypeIdentifiers

/// What each device used each day, as the CSV file Settings shares (#348), see `UsageCSV`. Like
/// `LogFile`, it's written when the share sheet asks for it. The sheet gets a copy, so ours can go when
/// Settings closes.
struct UsageFile: Transferable {
    let model: Model

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .commaSeparatedText) {
            SentTransferredFile(try await $0.model.writeUsage(), allowAccessingOriginalFile: false)
        }
    }
}
