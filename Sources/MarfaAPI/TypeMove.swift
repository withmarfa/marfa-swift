import Foundation
import Marfa
import MarfaTypes

/// Moves every item of one type to another, as a job on the server.
///
/// A type's identifier never changes, so a rename is registering the new type, moving the items and deleting the old
/// one. Read the finished job's `result`: `remaining` and `remainingHidden` say whether an item of the type is left,
/// and `settingsRewritten` whether folders, views and webhooks now name the new type.
extension Client {
    /// What a move would do, writing nothing.
    ///
    /// Throws what ``startMove(ofType:to:properties:expecting:)`` throws, such as `type_move_blocked`, apart from the
    /// refusals that come from running it.
    public func previewMove(
        ofType id: String, to target: String, properties: JSONObject? = nil, expecting instanceID: String? = nil
    ) async throws -> Components.Schemas.TypeMoveDryRun {
        _ = try Server.instanceHeaders(instanceID)
        let body = try moveBody(to: target, properties: properties, dryRun: true)
        return try await answer("moveType") {
            try await moveType(path: .init(id: id), headers: .init(xMarfaInstanceId: instanceID), body: .json(body))
                .ok.body.json
        }
    }

    /// Starts moving every item of `id`, in any state the credential can see, to `target`, and answers the job.
    ///
    /// `properties` merge into each item as it moves; a `null` value removes a property. The job runs on the server
    /// whatever happens to this call. Throws `MarfaError.server` with the code `type_move_blocked`, and moves nothing,
    /// when a setting names the type in a way a move cannot rewrite or an item holds rows in a table `target` does not
    /// declare.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here, and move nothing.
    public func startMove(
        ofType id: String, to target: String, properties: JSONObject? = nil, expecting instanceID: String? = nil
    ) async throws -> Components.Schemas.BulkActionJob {
        _ = try Server.instanceHeaders(instanceID)
        let body = try moveBody(to: target, properties: properties, dryRun: false)
        return try await answer("moveType") {
            try await moveType(path: .init(id: id), headers: .init(xMarfaInstanceId: instanceID), body: .json(body))
                .accepted.body.json
        }
    }

    /// Polls the move job `id` every `interval` until it ends, and answers it.
    ///
    /// A job that ended `failed` or `canceled` is answered, not thrown. Canceling the waiting task stops the wait, not the
    /// job; use ``cancel(moveJob:expecting:)`` for that.
    public func follow(moveJob id: String, every interval: Duration = .milliseconds(250)) async throws
        -> Components.Schemas.BulkActionJob
    {
        while true {
            let job = try await answer("getBulkActionJob") {
                try await getBulkActionJob(path: .init(id: id)).ok.body.json
            }
            switch job.status {
            case .queued, .inProgress: break
            case .completed, .failed, .canceled: return job
            case .other: if job.finishedAt != nil { return job }
            }
            do {
                try await Task.sleep(for: interval)
            } catch {
                throw MarfaError.canceled(message: "waiting for the move job \(id) was canceled; the job was not")
            }
        }
    }

    /// Asks the server to stop the move job `id`, and answers the job as it stands.
    ///
    /// Items already moved stay moved and no setting is rewritten.
    ///
    /// `instanceID` makes the server refuse with ``MarfaError/instanceChanged(message:server:)`` when another
    /// instance answers here, and cancel nothing.
    public func cancel(moveJob id: String, expecting instanceID: String? = nil) async throws
        -> Components.Schemas.BulkActionJob
    {
        _ = try Server.instanceHeaders(instanceID)
        return try await answer("cancelBulkActionJob") {
            try await cancelBulkActionJob(path: .init(id: id), headers: .init(xMarfaInstanceId: instanceID))
                .ok.body.json
        }
    }

    private func moveBody(to target: String, properties: JSONObject?, dryRun: Bool) throws
        -> Operations.MoveType.Input.Body.JsonPayload
    {
        let merged = try properties.map {
            try JSONDecoder().decode(
                Operations.MoveType.Input.Body.JsonPayload.PropertiesPayload.self,
                from: JSONEncoder().encode($0))
        }
        return .init(to: target, properties: merged, dryRun: dryRun)
    }
}
