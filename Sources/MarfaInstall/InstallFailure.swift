#if os(macOS)
import Foundation

/// Why a step of setting up, running or removing Marfa or the connector host did not finish.
///
/// A step that stops part-way can leave files behind; running it again is safe and repeats only what is not yet done.
/// Once ``LocalMarfa/install(passingOver:progress:)`` has made the service, running it again throws
/// ``Kind/alreadyInstalled(_:)``, and ``LocalMarfa/start(_:)`` and ``LocalMarfa/setupLink(for:)`` carry on.
public struct InstallFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// The step that did not finish.
    public enum Stage: Sendable, Hashable {
        /// Looking for a Marfa already on this Mac, finding the release and checking its proof and install script, or the script downloading the release.
        case downloading
        /// The install script checking the release and putting the programs in place.
        case installing
        /// `marfa server install` setting up and starting the server.
        case starting
        case setupLink
        case status
        case start
        case stop
        case restart
        case upgrade
        /// `marfa server uninstall`, or deleting the programs after it.
        case removing
        case connectorHostUpdate
        case connectorHostSettings
        /// The connector host installing, updating or removing the Apple bridge.
        case bridge
    }

    /// How it ended.
    public enum Kind: Sendable, Hashable {
        /// The app canceled it.
        case canceled
        /// It did not end within its time limit, and was stopped.
        case timedOut
        /// A release's file could not be downloaded, or GitHub could not say which release is the newest.
        case network
        /// The program refused, with ``InstallFailure/exitStatus`` and ``InstallFailure/reason``.
        ///
        /// The package refuses too, with no exit status, a release that is not digits and dots or has no install script
        /// an app can check.
        case refused
        /// The release's proof of origin does not hold or GitHub does not serve one, or its install script does not
        /// match, so nothing was run.
        ///
        /// Every release the package installs is published with its proof, so what was downloaded is not what the
        /// release's workflow made, whatever ``InstallConfiguration/requireReleaseProof`` says. Offer no way past it,
        /// and do not run the same install again.
        case proofFailed
        /// This version of the package cannot check the release's proof of origin, because the proof names a key or a
        /// format it does not know, so nothing was run.
        ///
        /// Whether the release's workflow made what was downloaded is not known: a new key at Sigstore causes this, and
        /// so can a forged proof. Offer no way past it. An update of the app may be able to check it.
        case proofOutdated
        /// The release's proof of origin could not be fetched in up to three tries over at most 90 seconds, for no
        /// connection, a time-out, a rate limit or a server error, so nothing was run.
        ///
        /// A download server or network can cause this on purpose. For ``LocalMarfa``, an app may ask the person whether
        /// to install without it, and if they agree, run the install again with
        /// ``InstallConfiguration/requireReleaseProof`` off, which runs the script with nothing to prove who made it.
        /// ``LocalConnectorHost`` has no way past it: check again later.
        case proofUnavailable
        /// A Marfa is already on this Mac, so ``LocalMarfa/install(passingOver:progress:)`` changed nothing.
        ///
        /// Offer to use it, or to move it to a newer release with ``LocalMarfa/installPrograms(for:progress:)`` and then
        /// ``LocalMarfa/upgrade(_:)``.
        case alreadyInstalled(FoundMarfa)
        /// A LaunchAgent runs a Marfa from a folder that is gone or holds no install, such as one on a disk that is
        /// not connected. Nothing was changed.
        ///
        /// Do not say that it was deleted, which is not known. Offer to look again once the disk is connected, or to set
        /// up a new Marfa with ``LocalMarfa/install(passingOver:progress:)``.
        case installMissing(FoundMarfa)
        /// A LaunchAgent of the install's name runs a Marfa in another folder, `folder`. Nothing was done to either.
        ///
        /// The command line finds a service by its name alone, so it would act on the other one. Give a new install
        /// another ``InstallConfiguration/name``. Kept data keeps its name, so it waits until the other is removed.
        case nameInUse(folder: URL)
        /// The `marfa` that runs the install is gone, so the install can neither be read nor started.
        ///
        /// ``LocalMarfa/installPrograms(for:progress:)`` and then ``LocalMarfa/upgrade(_:)`` give it programs again, from
        /// ``InstallConfiguration/programs``.
        case programsMissing(FoundMarfa)
        /// The Marfa that a call was given is not what is there: its LaunchAgent or the program that runs it is another,
        /// or it is gone. Nothing was changed.
        ///
        /// Call ``LocalMarfa/status(showing:)`` again, and show the person what it gives before you act on it.
        case marfaChanged
        /// Homebrew installed the programs, so nothing was changed. `command` is what the person runs in Terminal to
        /// do what was asked.
        case ownedByHomebrew(FoundMarfa, command: String)
        /// The connector host here is already linked to a Marfa. Nothing was changed, and the new link was not used.
        ///
        /// ``LocalConnectorHost/install(_:link:arguments:progress:)`` says how to replace its link.
        case hostAlreadyLinked
        /// The connector host is older than 0.0.72, the first that looks after the Apple bridge. Nothing was changed.
        ///
        /// ``LocalConnectorHost/update()`` it, and try again.
        case hostTooOld
        /// The Apple bridge can't run on this Mac, such as on an older macOS than it needs. Nothing was changed.
        case bridgeUnsupported
        /// The new version of the Apple bridge did not start, so the previous one is back. The reason says whether that
        /// one runs.
        case bridgePutBack
        /// The connector host refused to touch the Apple bridge, and nothing was changed: the release's proof,
        /// signature or version does not check out, or the bridge here is not one that WithMarfa signed.
        case bridgeRefused
        /// The program was ended by a signal from elsewhere.
        case killed
        /// The program finished but printed an answer this package cannot read.
        case unreadable
        /// The program is not there, or could not be started.
        case notStarted
    }

    public let stage: Stage
    public let kind: Kind
    /// The program's exit status, when it ended on its own.
    public let exitStatus: Int32?
    /// The program's own reason, such as the install script's last `marfa install:` line or the command line's error
    /// message, which can run to several lines.
    public let reason: String
    /// The command line's error code, such as `usage` or `install`.
    public let code: String?

    public init(stage: Stage, kind: Kind, exitStatus: Int32? = nil, reason: String, code: String? = nil) {
        self.stage = stage
        self.kind = kind
        self.exitStatus = exitStatus
        self.reason = reason
        self.code = code
    }

    /// The reason's first line, for a short message; ``FoundMarfa/log`` holds the rest of a server's story.
    public var summary: String {
        String(reason.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first ?? "")
    }

    public var description: String { reason }
}

// What a command line or script said when it failed.
struct Refusal: Sendable, Hashable {
    let reason: String
    let code: String?
    let serverCode: String?

    // The command line's `--json` refusal is the last line of standard error, `{"error":{"code","message"},"exit"}`.
    static func commandLine(_ result: ProgramResult) -> Refusal {
        if let last = result.errors.last(where: { !$0.isEmpty }),
            let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(last.utf8))
        {
            return Refusal(
                reason: envelope.error.message, code: envelope.error.code, serverCode: envelope.error.server?.code)
        }
        return plain(result, prefix: "marfa: ")
    }

    // `install.sh` writes each refusal as `marfa install: <reason>`, and the connector host and its installer as
    // `marfa-connector-host: <reason>`.
    static func plain(_ result: ProgramResult, prefix: String) -> Refusal {
        let errors = result.errors.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if let marked = errors.last(where: { $0.hasPrefix(prefix) }) {
            return Refusal(reason: String(marked.dropFirst(prefix.count)), code: nil, serverCode: nil)
        }
        if let last = errors.last ?? result.output.last(where: { !$0.isEmpty }) {
            return Refusal(reason: last, code: nil, serverCode: nil)
        }
        return Refusal(reason: "", code: nil, serverCode: nil)
    }

    // The connector host's `bridge` writes one message, which can run to several lines.
    static func whole(_ result: ProgramResult) -> Refusal {
        let message = result.errors.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return Refusal(reason: message, code: nil, serverCode: nil)
    }

    private struct Envelope: Decodable {
        struct Server: Decodable { let code: String? }
        struct Body: Decodable {
            let code: String?
            let message: String
            let server: Server?
        }
        let error: Body
    }
}

extension InstallFailure {
    // Every end but a clean exit 0, and a launch that failed, become a failure of `stage`.
    static func of(
        _ result: ProgramResult, stage: Stage, program: String, refusal: (ProgramResult) -> Refusal,
        kinds: [Int32: Kind] = [:]
    ) -> InstallFailure? {
        switch result.end {
        case .exited(0): return nil
        case .exited(let status):
            let said = refusal(result)
            return InstallFailure(
                stage: stage, kind: kinds[status] ?? .refused, exitStatus: status,
                reason: said.reason.isEmpty
                    ? "\(program) ended with status \(status) and gave no reason." : said.reason,
                code: said.code)
        case .signaled(let signal):
            return InstallFailure(
                stage: stage, kind: .killed, reason: "\(program) was ended by signal \(signal) before it finished.")
        case .timedOut:
            return InstallFailure(
                stage: stage, kind: .timedOut, reason: "\(program) did not finish in time, so it was stopped.")
        case .canceled:
            return InstallFailure(stage: stage, kind: .canceled, reason: "\(program) was canceled.")
        }
    }

    static func notStarted(_ failure: LaunchFailure, stage: Stage) -> InstallFailure {
        InstallFailure(stage: stage, kind: .notStarted, reason: failure.message)
    }
}
#endif
