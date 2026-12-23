import Foundation
import OSLog
import UniformTypeIdentifiers

/// Import recovery guide
///
/// Settles or cleans up what an earlier process left in the import journal, once,
/// when `MediaOperationCoordinator` starts and before it runs any import. Every row
/// it finds belongs to a process that has ended: an import of this process is never
/// "recovered", so recovery can never remove a staging file a running copy is
/// writing or abandon a row a running copy will settle.
///
/// For an import entry, the journal names every staging file the entry created, the
/// primary's and each companion's (ARC-048). Companion staging files are always
/// removed: recovery publishes a primary it can prove, never a companion, so such an
/// item stays incomplete and its companion stays on the card. The primary follows its
/// phase: an unfinished copy is removed, a ready one is published and settled unless
/// a foreign file took its name, a published one is settled once its bytes are proven
/// ours. A row is deleted only once its staging files are gone; one whose file will
/// not go is kept as `abandoned` for the next launch. A card erase is never resumed: what
/// it did not delete stays on the card until the user erases again (ADR 0026).
struct MediaImportRecovery {
    let store: CatalogStore
    var materializationRequester: MaterializationRequesting?

    func run() async {
        let signpost = OtosSignpost.catalog.beginInterval("ImportJournalRecovery")
        defer { OtosSignpost.catalog.endInterval("ImportJournalRecovery", signpost) }
        let operations: [ActiveFileOperation]
        do {
            operations = try await store.backgroundReads.activeImportOperations()
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "journalUnreadable", fields: [
                "error": String(describing: error),
            ])
            return
        }
        OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "start", fields: [
            "importRows": "\(operations.count)",
        ])
        for operation in operations {
            await recover(operation)
        }
        // Every import an earlier run began has ended: the versions of the RAWs each brought
        // may be let go (ADR 0091). A failure leaves them recorded as copying until the next launch.
        do {
            try await store.endRawVersionImports()
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "rawVersionImportsNotEnded", fields: [
                "error": String(describing: error),
            ])
        }
    }

    // MARK: - Import entries

    private enum Ownership {
        case proven(byteSize: Int64, modifiedAt: Date)
        case foreign
        case deferredMaterialization
    }

    private func recover(_ operation: ActiveFileOperation) async {
        let lease: RootNamespaceMutationLease
        let acquisition = await store.acquireNamespaceMutationLease(
            for: operation.destinationRootPath,
            owner: .importPublication
        )
        switch acquisition {
        case let .acquired(acquired):
            lease = acquired
        case let .busy(owner):
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "deferred", fields: [
                "reason": "namespaceBusy",
                "heldBy": owner.rawValue,
                "rootPath": operation.destinationRootPath.rawValue,
            ])
            return
        case .rootNotRegistered, .catalogUnavailable:
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "deferred", fields: [
                "reason": acquisition.logReason,
                "rootPath": operation.destinationRootPath.rawValue,
            ])
            return
        }
        await recoverHoldingLease(operation)
        _ = await store.releaseNamespaceMutationLease(lease)
    }

    /// The caller holds the destination root's namespace lease.
    private func recoverHoldingLease(_ operation: ActiveFileOperation) async {
        OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: operation.phase.rawValue, fields: [
            "key": operation.operationKey.rawValue,
            "stagingFiles": "\(operation.stagingFiles.count)",
        ])
        // Companions are never published by recovery.
        guard ImportStaging.remove(operation.companionStagingURLs, key: operation.operationKey, reason: "recovery") else {
            await keepAbandoned(operation)
            return
        }
        var operation = operation
        operation.companionStagingURLs = []
        let final = operation.destinationRootPath.url
            .appendingPathComponent(operation.destinationRelativePath.rawValue)
        let finalExists = FileManager.default.fileExists(atPath: final.path)
        let staging = operation.stagingURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }

        switch operation.phase {
        case .copying, .abandoned:
            await discard(operation, reason: "incompleteCopy")
        case .readyToPublish:
            if let staging {
                if finalExists {
                    // Both exist: the final occupant is not provably ours. Only the
                    // journaled staging file belongs to Otos.
                    await recordForeignAndDiscard(operation)
                    return
                }
                switch ExclusivePublication.publish(staging: staging, final: final) {
                case .published:
                    await persistPublished(operation, final: final)
                case .destinationExists:
                    await recordForeignAndDiscard(operation)
                case let .failed(failure):
                    OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "publishFailed", fields: [
                        "key": operation.operationKey.rawValue,
                        "detail": failure.detail,
                    ])
                    await discard(operation, reason: "publishFailed")
                }
            } else if finalExists {
                await settleIfOwned(operation, final: final)
            } else {
                await discard(operation, reason: "incompletePublish")
            }
        case .publishedPendingSettlement:
            if finalExists {
                await settleIfOwned(operation, final: final)
            } else {
                await discard(operation, reason: "publishedFinalMissing")
            }
        }
    }

    /// Removes the entry's staging files and then its row. A file that will not go
    /// keeps the row, marked `abandoned`, for the next launch.
    private func discard(_ operation: ActiveFileOperation, reason: String) async {
        guard ImportStaging.remove(operation.stagingFiles, key: operation.operationKey, reason: reason) else {
            await keepAbandoned(operation)
            return
        }
        do {
            try await store.abandonImportOperation(key: operation.operationKey)
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "discarded", fields: [
                "key": operation.operationKey.rawValue,
                "reason": reason,
            ])
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "discardFailed", fields: [
                "key": operation.operationKey.rawValue,
                "reason": reason,
                "error": String(describing: error),
            ])
        }
    }

    private func keepAbandoned(_ operation: ActiveFileOperation) async {
        var abandoned = operation
        abandoned.phase = .abandoned
        abandoned.updatedAt = Date()
        do {
            try await store.recordImportOperationProgress(abandoned)
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "abandonRecordFailed", fields: [
                "key": operation.operationKey.rawValue,
                "error": String(describing: error),
            ])
        }
    }

    private func recordForeignAndDiscard(_ operation: ActiveFileOperation) async {
        await store.recordForeignOccupant(
            root: operation.destinationRootPath,
            relativePath: operation.destinationRelativePath
        )
        await discard(operation, reason: "foreignOccupant")
    }

    private func persistPublished(_ operation: ActiveFileOperation, final: URL) async {
        let values: URLResourceValues
        do {
            values = try final.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "finalFactsUnavailable", fields: [
                "key": operation.operationKey.rawValue,
                "error": String(describing: error),
            ])
            return
        }
        guard values.fileSize != nil, let modifiedAt = values.contentModificationDate else {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "finalFactsUnavailable", fields: [
                "key": operation.operationKey.rawValue,
            ])
            return
        }
        var pending = operation
        pending.phase = .publishedPendingSettlement
        pending.stagingURL = nil
        pending.destinationModifiedAt = modifiedAt
        pending.updatedAt = Date()
        do {
            try await store.recordImportOperationProgress(pending)
        } catch {
            OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "publishedPendingSettlementFailed", fields: [
                "key": operation.operationKey.rawValue,
                "error": String(describing: error),
            ])
            return
        }
        await settleIfOwned(pending, final: final)
    }

    private func settleIfOwned(_ operation: ActiveFileOperation, final: URL) async {
        switch await ownership(of: final, for: operation) {
        case let .proven(byteSize, modifiedAt):
            do {
                _ = try await store.backgroundReads.settleImportedAsset(
                    operation: operation,
                    byteSize: byteSize,
                    contentModifiedAt: modifiedAt,
                    companions: []
                )
                // Crash recovery settles the same way, so it releases the same way:
                // otherwise an interrupted run leaves its staged source bytes forever.
                StagedSourceReleaser.releaseIfCached(
                    kind: operation.sourceKind,
                    sourceURL: operation.sourceRootPath.url
                        .appendingPathComponent(operation.sourceRelativePath.rawValue),
                    stagingContainers: store.stagingContainers
                )
            } catch {
                OtosLog.catalog.errorOperation("mediaOperation.recover", phase: "settleFailed", fields: [
                    "key": operation.operationKey.rawValue,
                    "error": String(describing: error),
                ])
            }
        case .foreign:
            await recordForeignAndDiscard(operation)
        case .deferredMaterialization:
            return
        }
    }

    private func ownership(of final: URL, for operation: ActiveFileOperation) async -> Ownership {
        guard let expectedModifiedAt = operation.destinationModifiedAt,
              let expectedHash = operation.contentHash
        else {
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "foreignOccupant", fields: [
                "key": operation.operationKey.rawValue,
                "reason": "missingOwnershipFacts",
            ])
            return .foreign
        }
        let id = MediaAssetID(libraryRootPath: operation.destinationRootPath, relativePath: operation.destinationRelativePath)
        // Where the published file is has one owner (`locality(of:)`, ADR 0046 §4): a
        // fetchable one is downloaded deliberately before its bytes are hashed.
        if let materializationRequester, await materializationRequester.locality(of: id).isFetchable(at: .background) {
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "materializing", fields: [
                "key": operation.operationKey.rawValue,
            ])
            _ = await materializationRequester.materialize(
                MaterializationCoordinator.Request(
                    id: id,
                    sourceSize: operation.sourceByteSize,
                    isVideo: UTType(filenameExtension: final.pathExtension)?.conforms(to: .movie) == true,
                    priority: .background
                )
            )
        }
        // The re-check immediately before the hash reads the bytes (ADR 0008).
        guard FileMaterialization.status(of: final) == .materialized else {
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "deferredMaterialization", fields: [
                "key": operation.operationKey.rawValue,
            ])
            return .deferredMaterialization
        }
        guard case let .complete(actualHash) = ContentHasher().hashMaterializedFile(at: final) else {
            return .deferredMaterialization
        }
        let values: URLResourceValues
        do {
            values = try final.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            return .deferredMaterialization
        }
        guard let actualSize = values.fileSize,
              let actualModifiedAt = values.contentModificationDate,
              Int64(actualSize) == operation.sourceByteSize,
              Int(actualModifiedAt.timeIntervalSince1970) == Int(expectedModifiedAt.timeIntervalSince1970),
              actualHash == expectedHash
        else {
            OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "foreignOccupant", fields: [
                "key": operation.operationKey.rawValue,
            ])
            return .foreign
        }
        OtosLog.catalog.noticeOperation("mediaOperation.recover", phase: "publishedByOperation", fields: [
            "key": operation.operationKey.rawValue,
        ])
        return .proven(byteSize: Int64(actualSize), modifiedAt: actualModifiedAt)
    }
}
