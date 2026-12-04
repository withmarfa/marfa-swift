import Foundation
internal import MarfaCore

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
        guard let core = MarfaCore.transferFormatForExtension(extension: fileExtension) else { return nil }
        self.init(core)
    }

    init(_ core: MarfaCore.TransferFormat) {
        switch core {
        case .csv: self = .csv
        case .tsv: self = .tsv
        case .json: self = .json
        case .jsonLines: self = .jsonLines
        case .xlsx: self = .xlsx
        }
    }

    var core: MarfaCore.TransferFormat {
        switch self {
        case .csv: .csv
        case .tsv: .tsv
        case .json: .json
        case .jsonLines: .jsonLines
        case .xlsx: .xlsx
        }
    }
}

/// How to read a file, beyond its format.
public struct FileReadOptions: Sendable, Hashable {
    /// The text encoding of a delimited or JSON file, such as `windows-1252`.
    ///
    /// UTF-8 where `nil`; a byte order mark is read past.
    public var encoding: String?
    /// The sheet of a workbook that has several.
    public var sheet: String?

    public init(encoding: String? = nil, sheet: String? = nil) {
        self.encoding = encoding
        self.sheet = sheet
    }
}

/// What a file holds, to show before the person says what to do with it.
public struct FileSummary: Sendable, Hashable {
    /// The sheet's name, for a workbook.
    public let sheet: String?
    public let headers: [String]
    public let records: UInt64

    init(_ core: MarfaCore.SheetSummary) {
        sheet = core.sheet
        headers = core.headers
        records = core.records
    }
}

/// Where an import writes.
public enum ImportTarget: Sendable, Hashable {
    /// Items of an existing type, which an import never makes.
    case items(type: String)
    /// The rows of the table named `table` that the item `item` holds.
    case rows(item: String, table: String)
}

/// Sends a header of the file to a column or field.
public struct ColumnMapping: Sendable, Hashable {
    public var header: String
    public var to: String

    public init(header: String, to: String) {
        self.header = header
        self.to = to
    }
}

/// The layout of one header's dates, such as `DD/MM/YYYY`.
public struct ColumnDateFormat: Sendable, Hashable {
    public var header: String
    public var format: String

    public init(header: String, format: String) {
        self.header = header
        self.format = format
    }
}

/// What the person chose beyond the file and the target.
///
/// Nothing is guessed: a date such as `03/04/2026` is refused until a layout is given.
public struct ImportOptions: Sendable, Hashable {
    /// Names the import, which is required for items: they are written under the source `import:<type>/<name>`.
    public var name: String
    public var mapping: [ColumnMapping]
    /// Headers left out.
    public var skip: [String]
    /// The header whose values find the row or item a record is for.
    public var matchKey: String?
    /// The header of Marfa row or item ids, to match on instead of a key.
    public var matchID: String?
    /// Whether a blank cell clears the value it maps to.
    ///
    /// Otherwise a blank cell changes nothing.
    public var clearBlanks: Bool
    /// The layout of dates in text, for every column without its own.
    public var dateFormat: String?
    public var columnDateFormats: [ColumnDateFormat]
    /// The IANA zone of times written without an offset, such as `Europe/London`.
    public var timeZone: String?

    public init(
        name: String = "", mapping: [ColumnMapping] = [], skip: [String] = [], matchKey: String? = nil,
        matchID: String? = nil, clearBlanks: Bool = false, dateFormat: String? = nil,
        columnDateFormats: [ColumnDateFormat] = [], timeZone: String? = nil
    ) {
        self.name = name
        self.mapping = mapping
        self.skip = skip
        self.matchKey = matchKey
        self.matchID = matchID
        self.clearBlanks = clearBlanks
        self.dateFormat = dateFormat
        self.columnDateFormats = columnDateFormats
        self.timeZone = timeZone
    }

    var core: MarfaCore.ImportOptions {
        MarfaCore.ImportOptions(
            name: name, mapping: mapping.map { MarfaCore.ColumnMapping(header: $0.header, to: $0.to) },
            skip: skip, matchKey: matchKey, matchId: matchID, kinds: [], clearBlanks: clearBlanks,
            dateFormat: dateFormat,
            columnDateFormats: columnDateFormats.map {
                MarfaCore.ColumnDateFormat(header: $0.header, format: $0.format)
            },
            timeZone: timeZone)
    }
}

/// Where a header of the file goes: `to` is `nil` where it is not imported.
public struct ColumnRoute: Sendable, Hashable {
    public let header: String
    public let to: String?

    init(_ core: MarfaCore.ColumnRoute) {
        header = core.header
        to = core.to
    }
}

/// Where a record stands in its file.
public enum RecordPlace: Sendable, Hashable {
    /// A line of a delimited or JSON Lines file, from 1.
    case line(Int)
    /// A row of a sheet, as the sheet numbers it.
    case row(Int)
    /// The place of an object in a JSON list, from 1.
    case record(Int)

    init(_ core: MarfaCore.RecordPlace) {
        switch core {
        case .line(let number): self = .line(Int(clamping: number))
        case .row(let number): self = .row(Int(clamping: number))
        case .record(let number): self = .record(Int(clamping: number))
        }
    }
}

/// Why a cell or a record is refused, in a sentence that says what to do.
public struct RefusalReason: Sendable, Hashable {
    /// The file's header of the cell, where a cell is at fault.
    public let header: String?
    /// The column or field the cell goes to.
    public let column: String?
    public let message: String

    init(_ core: MarfaCore.RefusalReason) {
        header = core.header
        column = core.column
        message = core.message
    }
}

/// A value an import would change: what Marfa holds and what the file says.
public struct FieldChange: Sendable, Hashable {
    public let field: String
    public let current: JSONValue
    public let file: JSONValue
}

public enum PreviewOutcome: Sendable, Hashable {
    case new
    case changed([FieldChange])
    case unchanged
    case refused([RefusalReason])
}

public struct PreviewedRecord: Sendable, Hashable {
    public let place: RecordPlace
    /// The value that found the record, where there is a key.
    public let key: String?
    public let outcome: PreviewOutcome
}

public struct PreviewCounts: Sendable, Hashable {
    public let new: UInt64
    public let changed: UInt64
    public let unchanged: UInt64
    public let refused: UInt64
}

/// A new record with the values the file gives it.
public struct PreviewSample: Sendable, Hashable {
    public let place: RecordPlace
    public let key: String?
    /// By column or field.
    public let values: JSONObject
}

/// What an import would do, read from the file and from Marfa before anything is written.
public struct TransferPreview: Sendable, Hashable {
    public let counts: PreviewCounts
    public let records: [PreviewedRecord]
    /// The first new records, up to five.
    public let samples: [PreviewSample]

    init(_ core: MarfaCore.TransferPreview) {
        counts = PreviewCounts(
            new: core.counts.new, changed: core.counts.changed, unchanged: core.counts.unchanged,
            refused: core.counts.refused)
        samples = core.samples.map {
            PreviewSample(place: RecordPlace($0.place), key: $0.key, values: JSONObject($0.values))
        }
        records = core.records.map { record in
            PreviewedRecord(
                place: RecordPlace(record.place), key: record.key,
                outcome: {
                    switch record.outcome {
                    case .new: .new
                    case .changed(let changes):
                        .changed(
                            changes.map {
                                FieldChange(field: $0.field, current: JSONValue($0.current), file: JSONValue($0.file))
                            })
                    case .unchanged: .unchanged
                    case .refused(let reasons): .refused(reasons.map(RefusalReason.init))
                    }
                }())
        }
    }
}

/// A record the import did not write, and why.
public struct UnwrittenRecord: Sendable, Hashable {
    public let place: RecordPlace
    public let key: String?
    public let note: String

    init(_ core: MarfaCore.UnwrittenRecord) {
        place = RecordPlace(core.place)
        key = core.key
        note = core.note
    }
}

public struct RefusedRecord: Sendable, Hashable {
    public let place: RecordPlace
    public let reasons: [RefusalReason]
}

/// An item the import changed, with its versions before and after.
public struct ChangedItem: Sendable, Hashable {
    public let id: String
    /// The version the import read and wrote over.
    public let before: UInt64?
    /// The version Marfa held when the import last read it, which can include a later edit by someone else.
    public let after: UInt64?
}

/// What undoing an import needs.
public struct TransferUndo: Sendable, Hashable {
    /// The row batches that were written, in the order sent.
    ///
    /// Each is undone as one.
    public let rowBatches: [String]
    /// The new items, which can go to the bin.
    public let createdItems: [String]
    /// The items that changed, whose earlier versions Marfa keeps.
    public let changedItems: [ChangedItem]
}

/// What an import did, true at any point it stopped: every record is in exactly one place.
public struct TransferReport: Sendable, Hashable {
    public let created: UInt64
    public let updated: UInt64
    /// Records that already held what the file says.
    public let unchanged: UInt64
    public let refused: [RefusedRecord]
    /// Records whose row or item changed after the preview, left as they are.
    public let changedSincePreview: [UnwrittenRecord]
    /// Records Marfa refused when they were sent.
    public let failed: [UnwrittenRecord]
    /// Records sent whose outcome is not known and could not be read.
    public let unsettled: [UnwrittenRecord]
    /// Records never sent.
    public let notAttempted: UInt64
    /// Why the import stopped before the end, in a sentence for the person.
    public let stopped: String?
    /// The error that ended the import early, where one did, and ``MarfaError/canceled(message:)`` for a cancellation.
    public let cause: MarfaError?
    /// Every record written or already held, and nothing refused, failed or left.
    public let complete: Bool
    public let undo: TransferUndo

    init(_ core: MarfaCore.TransferReport, cause: MarfaError? = nil) {
        created = core.created
        updated = core.updated
        unchanged = core.unchanged
        refused = core.refused.map {
            RefusedRecord(place: RecordPlace($0.place), reasons: $0.reasons.map(RefusalReason.init))
        }
        changedSincePreview = core.changedSincePreview.map(UnwrittenRecord.init)
        failed = core.failed.map(UnwrittenRecord.init)
        unsettled = core.unsettled.map(UnwrittenRecord.init)
        notAttempted = core.notAttempted
        stopped = core.stopped
        self.cause = cause
        complete = core.complete
        undo = TransferUndo(
            rowBatches: core.undo.rowBatches, createdItems: core.undo.createdItems,
            changedItems: core.undo.changedItems.map { ChangedItem(id: $0.id, before: $0.before, after: $0.after) })
    }
}

/// How an export writes its file.
public struct ExportOptions: Sendable, Hashable {
    /// Puts `'` in front of each text cell a spreadsheet may run as a formula, in CSV and TSV only.
    ///
    /// JSON and JSON Lines refuse it. The cell is changed, and ``ExportReport/guardedCells`` counts them.
    public var guardFormulas: Bool
    /// Starts a CSV or TSV file with a UTF-8 byte order mark, which Excel needs to read accents.
    ///
    /// JSON and JSON Lines refuse it.
    public var byteOrderMark: Bool

    public init(guardFormulas: Bool = false, byteOrderMark: Bool = false) {
        self.guardFormulas = guardFormulas
        self.byteOrderMark = byteOrderMark
    }

    var core: MarfaCore.ExportOptions {
        MarfaCore.ExportOptions(guardFormulas: guardFormulas, byteOrderMark: byteOrderMark)
    }
}

/// What an export wrote, and what it left out or could not show.
public struct ExportReport: Sendable, Hashable {
    public let records: UInt64
    /// Text cells that start with `=`, `+`, `-`, `@`, a tab or a carriage return.
    public let formulaCells: UInt64
    /// Cells the formula guard changed.
    public let guardedCells: UInt64
    /// The type of the items written, for an export of items.
    public let type: String?
    /// For items, how many of each other type were left out, which only happens when the export named its type.
    public let leftOut: [String: Int]
    /// How many records held a name the columns or fields do not declare, which the file does not show.
    public let undeclaredRecords: Int
    /// The names that no column or field declares.
    public let undeclaredNames: [String]
    /// For rows, how many hold a cell naming an item the credential cannot read, written empty.
    public let rowsWithWithheldItems: Int
}
