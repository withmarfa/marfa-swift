import Foundation
import Marfa

/// Why the server refused an owner call that is not about connectors, for the refusals an app tells apart.
///
/// A refusal every call can meet stays a ``MarfaError`` case.
///
/// ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` and
/// ``MarfaError/appSignInRequired(message:server:)`` are for a call that needs a sign-in from the last fifteen
/// minutes: a ``Server`` set up with ``Server/confirming(from:prefersEphemeralWebBrowserSession:)`` signs the owner in
/// again by itself.
///
/// ``MarfaError/forbidden(code:message:server:)`` (`server.details.required_scope` names the permission),
/// ``MarfaError/instanceChanged(message:server:)`` and ``MarfaError/rateLimited(code:message:retryAfterSeconds:server:)``.
public enum OwnerRefusal: Sendable, Hashable {
    /// The server is restoring a backup or an archive, so it takes no write now (503 `write_contention`).
    case restoreRunning
    /// Another write held the database too long; nothing changed, so ask again (503 `write_contention`).
    case writeContention
    /// A file store did not answer in time, or has not finished an earlier write (503 `blob_store_unavailable`).
    case storeUnavailable
    /// The settings or the link changed while the call ran, and nothing was kept; send it again (409 `conflict`).
    case changedDuringCall

    /// No newer release has been found, or the check is off (409 `update_not_ready`).
    case updateNotReady
    /// This server cannot update itself (409 `update_unavailable`); `step` says what to do on its host.
    case updateUnavailable(release: String?, step: String?)

    /// This instance runs no housekeeping job of that name (404 `housekeeping_job_not_found`).
    case housekeepingJobNotFound
    /// The job, a backup, an adopt or a restore is already running (409 `housekeeping_job_running`).
    case housekeepingJobRunning

    /// The instance has nowhere to put backups (409 `no_backup_destination`).
    case noBackupDestination
    /// The backup folder or object store holds no backup of that name from that instance (404 `backup_not_found`).
    case backupNotFound
    /// Files the backup names are absent, altered or archived (409 `backup_files_missing`), by hash.
    case backupFilesMissing(blobs: [String])
    /// Parts the backup names are absent, altered or archived (409 `backup_parts_missing`).
    case backupPartsMissing(parts: [String])
    /// An item or edge could not be restored from what the export or backup would hold (409
    /// `export_entry_unrestorable`); `entry` is what the server named.
    case entryUnrestorable(entry: JSONValue?)
    /// The enforcement settings do not read, so an archive export is refused (409 `enforcement_unreadable`).
    case enforcementUnreadable
    /// A restored type's `link_field` has two items that share a value (409 `link_taken`).
    case linkTaken
    /// A restored connector's source is held here (409 `connector_source_held`).
    case connectorSourceHeld

    /// No file has that hash, or nothing the credential can read references it (404 `blob_not_found`).
    case blobNotFound
    /// The store holds no copy of the file, or is not attached (404 `blob_copy_not_found`).
    case blobCopyNotFound
    /// Deleting the copy would leave fewer live copies than the minimum (409 `copies_below_minimum`).
    case copiesBelowMinimum
    /// A backup names the file, so its copy there stays (409 `copy_held_by_backup`).
    case copyHeldByBackup

    /// The change moves the sign-in address and was not confirmed (409 `sign_in_address_change_unconfirmed`).
    ///
    /// Show the owner what it does, then send it again confirmed.
    case signInAddressChangeUnconfirmed(consequences: [AddressConsequence])
    /// The new sign-in address does not answer as this instance (409 `sign_in_address_check_failed`), for `reason`
    /// where the server names it.
    case signInAddressCheckFailed(reason: String?)
    /// The enforcement settings changed since the revision sent (409 `version_conflict`).
    case enforcementChanged

    /// A link to Marfa Cloud is already linking, linked or unreadable (409 `cloud_link_exists`).
    case cloudLinkExists
    /// Marfa Cloud could not be reached or did not start the link (503 `cloud_unavailable`), for `reason` where named.
    case cloudUnavailable(reason: String?)
    /// This server runs with only its control socket, so Marfa Cloud has nothing to reach (409 `no_public_listener`).
    case noPublicListener

    /// No bulk action job has that ID (404 `bulk_job_not_found`).
    case bulkJobNotFound
    /// A purge was sent without its confirmation (400 `bulk_confirmation_required`).
    case purgeNotConfirmed
    /// More items match than `max_items` allows (400 `bulk_cap_exceeded`).
    case tooManyMatches
    /// The idempotency key was first used for a different request (422 `idempotency_key_reused`).
    case idempotencyKeyReused
}

extension MarfaError {
    /// What an owner call was refused for, or `nil` for every other error.
    public var ownerRefusal: OwnerRefusal? {
        switch self {
        case .notFound("housekeeping_job_not_found", _, _): .housekeepingJobNotFound
        case .notFound("backup_not_found", _, _): .backupNotFound
        case .notFound("blob_not_found", _, _): .blobNotFound
        case .notFound("blob_copy_not_found", _, _): .blobCopyNotFound
        case .notFound("bulk_job_not_found", _, _): .bulkJobNotFound
        case .validation("bulk_confirmation_required", _, _, _): .purgeNotConfirmed
        case .validation("bulk_cap_exceeded", _, _, _): .tooManyMatches
        case .validation("idempotency_key_reused", _, _, _): .idempotencyKeyReused
        case .server(503, "write_contention", _, let details, _):
            details?.object?["reason"]?.string == "restore_running" ? .restoreRunning : .writeContention
        case .server(503, "blob_store_unavailable", _, _, _): .storeUnavailable
        case .server(503, "cloud_unavailable", _, let details, _):
            .cloudUnavailable(reason: details?.object?["reason"]?.string)
        case .server(409, "conflict", _, _, _): .changedDuringCall
        case .server(409, "update_not_ready", _, _, _): .updateNotReady
        case .server(409, "update_unavailable", _, let details, _):
            .updateUnavailable(
                release: details?.object?["release"]?.string, step: details?.object?["step"]?.string)
        case .server(409, "housekeeping_job_running", _, _, _): .housekeepingJobRunning
        case .server(409, "no_backup_destination", _, _, _): .noBackupDestination
        case .server(409, "backup_files_missing", _, let details, _):
            .backupFilesMissing(blobs: details?.object?["missing_blobs"]?.array?.compactMap(\.string) ?? [])
        case .server(409, "backup_parts_missing", _, let details, _):
            .backupPartsMissing(parts: details?.object?["missing_parts"]?.array?.compactMap(\.string) ?? [])
        case .server(409, "export_entry_unrestorable", _, let details, _):
            .entryUnrestorable(entry: details?.object?["entry"])
        case .server(409, "enforcement_unreadable", _, _, _): .enforcementUnreadable
        case .server(409, "link_taken", _, _, _): .linkTaken
        case .server(409, "connector_source_held", _, _, _): .connectorSourceHeld
        case .server(409, "copies_below_minimum", _, _, _): .copiesBelowMinimum
        case .server(409, "copy_held_by_backup", _, _, _): .copyHeldByBackup
        case .server(409, "sign_in_address_change_unconfirmed", _, let details, _):
            .signInAddressChangeUnconfirmed(consequences: AddressConsequence.read(details))
        case .server(409, "sign_in_address_check_failed", _, let details, _):
            .signInAddressCheckFailed(reason: details?.object?["reason"]?.string)
        case .versionConflict: .enforcementChanged
        case .server(409, "cloud_link_exists", _, _, _): .cloudLinkExists
        case .server(409, "no_public_listener", _, _, _): .noPublicListener
        default: nil
        }
    }
}
