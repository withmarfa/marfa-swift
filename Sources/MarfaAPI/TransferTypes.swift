import Foundation
import Marfa
import MarfaTypes

/// A file format a transfer reads or writes.
public enum TransferFormat: Sendable, Hashable, CaseIterable {
    case csv
    case tsv
    case json
    case jsonLines
    case xlsx

    /// The formats an export writes: every one but ``xlsx``.
    public static var writable: [TransferFormat] { [.csv, .tsv, .json, .jsonLines] }

    /// The format a file extension names, such as `csv` or `ndjson`, in any case; `nil` for an extension no transfer reads.
    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "csv": self = .csv
        case "tsv": self = .tsv
        case "json": self = .json
        case "jsonl", "ndjson": self = .jsonLines
        case "xlsx": self = .xlsx
        default: return nil
        }
    }

    var importWire: Components.Schemas.TransferImport.FormatPayload {
        switch self {
        case .csv: .csv
        case .tsv: .tsv
        case .json: .json
        case .jsonLines: .jsonl
        case .xlsx: .xlsx
        }
    }

    func exportWire() throws(MarfaError) -> Components.Schemas.TransferExport.FormatPayload {
        switch self {
        case .csv: .csv
        case .tsv: .tsv
        case .json: .json
        case .jsonLines: .jsonl
        case .xlsx: throw .invalid(message: "an export writes csv, tsv, json or jsonl, never a workbook")
        }
    }

    var mediaType: String {
        switch self {
        case .csv: "text/csv"
        case .tsv: "text/tab-separated-values"
        case .json: "application/json"
        case .jsonLines: "application/x-ndjson"
        case .xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        }
    }
}

/// Where an import writes.
public enum ImportTarget: Sendable, Hashable {
    /// Items of the existing type `type`, saved under the source `import:<type>/<name>`.
    case items(type: String, name: String)
    /// The rows of the table named `table` that the item `item` holds.
    case rows(item: String, table: String)
    /// The rows of a new table item titled `title`, which Marfa makes from the file.
    case newTable(title: String)
}

/// What the person chose about how an import reads and matches the file.
///
/// A record with a date that reads two ways, such as `03/04/2026`, is refused until ``dateFormats`` names its layout.
public struct ImportOptions: Sendable, Hashable {
    /// The sheet of a workbook that has several.
    public var sheet: String?
    /// The text encoding of a text file, such as `windows-1252`; UTF-8 where `nil`.
    public var encoding: String?
    /// Where a header goes, as header and field or column name.
    public var map: [String: String]
    /// Headers left out.
    public var skip: [String]
    /// The header whose values find the record again, so a second run updates the records that differ and leaves only
    /// the records that already match unchanged.
    public var matchKey: String?
    /// The header of Marfa item or row ids, to match on instead of a key.
    public var matchID: String?
    /// The kind of each column of a new table, as header and kind.
    ///
    /// A header not named gets the first kind every one of its values fits, or `string` where none fits.
    public var kinds: [String: String]
    /// Whether a blank cell clears the value it maps to; otherwise it changes nothing.
    public var clearBlanks: Bool
    /// The layout of each header's dates, such as `DD/MM/YYYY`.
    public var dateFormats: [String: String]
    /// The IANA zone of times written without an offset, such as `Europe/London`.
    public var timeZone: String?
    /// A link to write from each item.
    ///
    /// Each is written `HEADER=EDGE_TYPE:TARGET`, and only an import of items takes them.
    public var links: [String]

    public init(
        sheet: String? = nil, encoding: String? = nil, map: [String: String] = [:], skip: [String] = [],
        matchKey: String? = nil, matchID: String? = nil, kinds: [String: String] = [:], clearBlanks: Bool = false,
        dateFormats: [String: String] = [:], timeZone: String? = nil, links: [String] = []
    ) {
        self.sheet = sheet
        self.encoding = encoding
        self.map = map
        self.skip = skip
        self.matchKey = matchKey
        self.matchID = matchID
        self.kinds = kinds
        self.clearBlanks = clearBlanks
        self.dateFormats = dateFormats
        self.timeZone = timeZone
        self.links = links
    }
}

/// Which items an export writes.
public enum ItemSelection: Sendable, Hashable {
    /// The items a property filter in the server's filter grammar matches, which must all be of one type.
    ///
    /// The export fails with `invalid_export`, naming the types, when they are not.
    case filter(String)
    /// The items of one type, optionally narrowed by a property filter in the server's filter grammar.
    case type(String, filter: String? = nil)
    /// The items a saved view lists, in its order. They must all be of one type unless `type` names it.
    case view(String, type: String? = nil)
}

/// How an export writes its file.
public struct ExportOptions: Sendable, Hashable {
    /// Puts `'` in front of each text cell a spreadsheet may run as a formula, in CSV and TSV only.
    public var guardFormulas: Bool
    /// The zone whose today a relative date in the selection's filter, or in the view's, counts from, or the device's
    /// when `nil`.
    ///
    /// The server refuses one for an export of rows. Where the device's zone has no IANA name, a relative date with
    /// `nil` here is refused `invalid`, and no export starts.
    public var timeZone: TimeZone?

    public init(guardFormulas: Bool = false, timeZone: TimeZone? = nil) {
        self.guardFormulas = guardFormulas
        self.timeZone = timeZone
    }
}

/// Called with each reading of a transfer as a call follows it, the answer to its start included, so a caller can
/// show its progress and keep its id.
///
/// The readings after a canceled task cancels the transfer are not passed; the ``TransferFailure`` holds the last.
public typealias TransferUpdate = @Sendable (Components.Schemas.Transfer) -> Void

/// What ``Server/cancelTransfer(_:requestTimeout:)`` found when it canceled a transfer.
public enum TransferCancellation: Sendable, Hashable {
    /// The transfer this credential started, read until it ended.
    case transfer(Components.Schemas.Transfer)
    /// The status of a transfer another credential started, which the server answers to a credential with
    /// `instance.maintain`.
    ///
    /// Its phase may still be `reading` or `writing`, and the call does not wait for it to end.
    case status(Components.Schemas.TransferStatus)
}

/// Why a transfer did not end as `completed`, or why contact with it was lost.
///
/// Every failure after the start carries the transfer's ``id``, which ``Server/transfer(_:requestTimeout:)`` reads and
/// ``Server/cancelTransfer(_:requestTimeout:)`` cancels.
public struct TransferFailure: Error, Sendable, Hashable, LocalizedError {
    public enum Kind: Sendable, Hashable {
        /// The server ended the transfer as `failed`.
        case failed
        /// A preview nobody confirmed in time ended as `expired`.
        case expired
        /// The transfer ended as `canceled`, by a canceled task or by a cancel sent from anywhere.
        ///
        /// ``TransferFailure/transfer`` holds its report, which lists what an import saved before it stopped.
        case canceled
        /// A request about the transfer failed and was not retried further.
        ///
        /// The transfer's end is known only where ``TransferFailure/transfer`` holds a reading that ended, such as an
        /// export whose file did not arrive.
        case request
        /// The transfer is in a phase this call did not expect.
        case unexpected
    }

    public let id: String
    public let kind: Kind
    /// The server's error code for a `failed` transfer, its word for a phase added since, or a code of the package's own.
    ///
    /// The package's own are `expired` for a preview nobody confirmed, `canceled` for a transfer that ended canceled,
    /// `request_failed`, `cancel_failed` for a cancel refused, not answered or answered with the status of another
    /// credential's transfer, `cancel_unfinished` for a canceled transfer still open two minutes later,
    /// `download_canceled` for a completed export whose task was canceled and `report_unreadable`.
    public let code: String
    public let message: String
    /// The error of the request, for ``Kind/request``.
    public let cause: MarfaError?
    /// The last reading of the transfer, which holds its report where it has one.
    public let transfer: Components.Schemas.Transfer?

    public var errorDescription: String? { message }
}
