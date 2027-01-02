import Foundation
import Marfa

/// Why the server refused an owner call, for the refusals an app tells apart.
///
/// Read it with ``MarfaError/ownerRefusal`` on the error of an owner call. A refusal every call can meet stays a
/// ``MarfaError`` case, and a 429 from any call is ``MarfaError/rateLimited(code:message:retryAfterSeconds:server:)``:
/// - ``MarfaError/validation(code:message:details:server:)``
/// - ``MarfaError/forbidden(code:message:server:)``, where `server.details.required_scope` names the permission
/// - ``MarfaError/confirmationRequired(maxAgeSeconds:message:server:)`` and
///   ``MarfaError/appSignInRequired(message:server:)``, for a call that needs a sign-in from the last fifteen
///   minutes: a ``Server`` set up with ``Server/confirming(from:prefersEphemeralWebBrowserSession:)`` signs the owner
///   in again by itself
/// - ``MarfaError/instanceChanged(message:server:)``
///
/// A connector the server does not know stays ``ConnectorRefusal/connectorNotFound``.
public enum OwnerRefusal: Sendable, Hashable {
    /// The server is restoring a backup or an archive, so it takes no write now (503 `write_contention`).
    case restoreRunning
    /// Another write held the database too long; nothing changed, so ask again (503 `write_contention`).
    case writeContention
    /// A file store did not answer in time, or has not finished an earlier write (503 `blob_store_unavailable`).
    case storeUnavailable
    /// What the call meant to change was taken, full or changed, and nothing was kept; read it again and decide (409
    /// `conflict`, which names neither a `source` nor a `reason`, as for an edge type, an endpoint, a grant or a
    /// restore).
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
    /// A plugin's connector or a live key holds the source (409 `connector_source_held`), also for a restored
    /// connector's source.
    case sourceHeld(plugin: String?, keyID: String?)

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
    /// A webhook or the enforcement settings changed since the version sent, and nothing was written (409
    /// `version_conflict`).
    ///
    /// `currentVersion` is the version to read again at; `nil` where the server named none.
    case changedSinceRead(currentVersion: Int?)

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
    /// More items than the call's cap would act on, so nothing was done (400 `bulk_cap_exceeded`); `cap` where the
    /// server names it.
    case bulkCapExceeded(cap: Int?)
    /// The idempotency key was first used for a different request (422 `idempotency_key_reused`).
    case idempotencyKeyReused

    /// No sign-in has that ID (404 `sign_in_not_found`).
    case signInNotFound
    /// No passkey has that ID (404 `passkey_not_found`).
    case passkeyNotFound
    /// No key the caller reaches has that ID, or it is revoked or has expired (404 `key_not_found`).
    case keyNotFound
    /// No app grant has that ID (404 `grant_not_found`).
    case grantNotFound
    /// No `app.<vendor>` namespace or no client of that ID (404 `not_found` from an app vendor call).
    case appVendorNotFound
    /// No webhook the caller reaches has that ID (404 `webhook_not_found`).
    case webhookNotFound
    /// No edge type has that ID (404 `edge_type_not_found`).
    case edgeTypeNotFound
    /// The connector has no inbound endpoint with that ID (404 `endpoint_not_found`).
    case endpointNotFound
    /// The connector has no inbound delivery with that ID (404 `delivery_not_found`).
    case deliveryNotFound

    /// Another live key holds the `source` the new key named as its own (409 `conflict` naming `details.source`).
    case keySourceTaken(source: String?)
    /// Edges of the edge type still exist, and the delete did not force (409 `edge_type_in_use`).
    case edgeTypeInUse
    /// A folder, view, webhook or table column outside the namespace names a type of the data (409 `type_in_use`).
    case typeInUse
    /// Another type names a type of the data as its parent (409 `type_has_subtypes`).
    case typeHasSubtypes
    /// The state the folder is in allows no revoke, as for a folder already revoked (400 `invalid_transition`).
    case invalidTransition
    /// The instance does not allow a webhook to reach an address that is not public (400 `validation_error` naming
    /// `allow_private_addresses`).
    ///
    /// The owner can allow it in the instance's settings, which asks for a sign-in from the last fifteen minutes.
    case privateAddressRefused
    /// The key or app already holds the most webhooks it may (409 `conflict` with `details.reason` `webhook_cap`);
    /// `cap` where the server names it.
    case webhookCap(cap: Int?)
    /// The delivery cannot be sent again (409 `conflict` with `details.reason`).
    case redeliveryRefused(reason: WebhookRedeliveryReason)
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
        case .notFound("sign_in_not_found", _, _): .signInNotFound
        case .notFound("passkey_not_found", _, _): .passkeyNotFound
        case .notFound("key_not_found", _, _): .keyNotFound
        case .notFound("grant_not_found", _, _): .grantNotFound
        case .notFound("not_found", _, _): .appVendorNotFound
        case .notFound("webhook_not_found", _, _): .webhookNotFound
        case .notFound("edge_type_not_found", _, _): .edgeTypeNotFound
        case .notFound("endpoint_not_found", _, _): .endpointNotFound
        case .notFound("delivery_not_found", _, _): .deliveryNotFound
        case .validation("bulk_confirmation_required", _, _, _): .purgeNotConfirmed
        case .validation("bulk_cap_exceeded", _, _, let server):
            .bulkCapExceeded(cap: server?.details?.object?["cap"]?.integer.flatMap { Int(exactly: $0) })
        case .validation("invalid_transition", _, _, _): .invalidTransition
        // The server marks this refusal only by naming the setting in the message (`events/address-refusal-setting`).
        case .validation("validation_error", let message, _, _) where message.contains("allow_private_addresses"):
            .privateAddressRefused
        case .validation("idempotency_key_reused", _, _, _): .idempotencyKeyReused
        case .server(503, "write_contention", _, let details, _):
            details?.object?["reason"]?.string == "restore_running" ? .restoreRunning : .writeContention
        case .server(503, "blob_store_unavailable", _, _, _): .storeUnavailable
        case .server(503, "cloud_unavailable", _, let details, _):
            .cloudUnavailable(reason: details?.object?["reason"]?.string)
        case .server(409, "conflict", _, let details, _):
            if let source = details?.object?["source"] {
                .keySourceTaken(source: source.string)
            } else if details?.object?["reason"]?.string == "webhook_cap" {
                .webhookCap(cap: details?.object?["cap"]?.integer.flatMap { Int(exactly: $0) })
            } else if let reason = details?.object?["reason"]?.string {
                .redeliveryRefused(reason: WebhookRedeliveryReason(reason))
            } else {
                .changedDuringCall
            }
        case .server(409, "edge_type_in_use", _, _, _): .edgeTypeInUse
        case .server(409, "type_in_use", _, _, _): .typeInUse
        case .server(409, "type_has_subtypes", _, _, _): .typeHasSubtypes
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
        case .server(409, "connector_source_held", _, let details, _) where details?.object?["connector_id"] == nil:
            .sourceHeld(plugin: details?.object?["plugin"]?.string, keyID: details?.object?["key_id"]?.string)
        case .server(409, "copies_below_minimum", _, _, _): .copiesBelowMinimum
        case .server(409, "copy_held_by_backup", _, _, _): .copyHeldByBackup
        case .server(409, "sign_in_address_change_unconfirmed", _, let details, _):
            .signInAddressChangeUnconfirmed(consequences: AddressConsequence.read(details))
        case .server(409, "sign_in_address_check_failed", _, let details, _):
            .signInAddressCheckFailed(reason: details?.object?["reason"]?.string)
        case .versionConflict(_, let server):
            .changedSinceRead(
                currentVersion: server?.details?.object?["version"]?.integer.flatMap { Int(exactly: $0) })
        case .server(409, "cloud_link_exists", _, _, _): .cloudLinkExists
        case .server(409, "no_public_listener", _, _, _): .noPublicListener
        default: nil
        }
    }
}
