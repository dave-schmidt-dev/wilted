import Foundation
import SwiftData
import WiltedDomain

enum LocalLibrarySchemaV24Models {
    /// V22's work ticket plus `serviceWaitCount`, how many times a speech-service
    /// outage parked the request (`parkRunningWorkTicketForSpeechService`). The
    /// default makes the migration lightweight: every row written before V24
    /// opens with 0.
    @Model final class WorkTicketRecord {
        @Attribute(.unique) var id: String
        var kind: String
        var subjectID: String
        var resolvedItemID: String?
        var requestSequence: Int
        var state: String
        var attemptCount: Int
        var failureKind: String?
        var lastFailureMessage: String?
        var nextEligibleAt: Date?
        var policySnapshot: Data?
        var processingPolicy: Data?
        var runID: String?
        var requestedAt: Date
        var updatedAt: Date
        var firstDeferredAt: Date?
        var deferralCount: Int?
        var serviceWaitCount: Int = 0

        init(_ value: WorkTicket) {
            id = value.id
            kind = value.kind.rawValue
            subjectID = value.subjectID
            resolvedItemID = value.resolvedItemID
            requestSequence = value.requestSequence
            state = value.state.rawValue
            attemptCount = value.attemptCount
            failureKind = value.failureKind
            lastFailureMessage = value.lastFailureMessage
            nextEligibleAt = value.nextEligibleAt?.date
            policySnapshot = value.policySnapshot
            processingPolicy = value.processingPolicy
            runID = value.runID
            requestedAt = value.requestedAt.date
            updatedAt = value.updatedAt.date
            firstDeferredAt = value.firstDeferredAt?.date
            deferralCount = value.deferralCount
            serviceWaitCount = value.serviceWaitCount
        }

        /// Overwrites every field but `id`/`kind`/`subjectID`. A re-admission
        /// keeps that durable key but replaces its attempt identity and intake
        /// time with the newer request.
        func apply(_ value: WorkTicket) {
            resolvedItemID = value.resolvedItemID
            requestSequence = value.requestSequence
            state = value.state.rawValue
            attemptCount = value.attemptCount
            failureKind = value.failureKind
            lastFailureMessage = value.lastFailureMessage
            nextEligibleAt = value.nextEligibleAt?.date
            policySnapshot = value.policySnapshot
            processingPolicy = value.processingPolicy
            runID = value.runID
            requestedAt = value.requestedAt.date
            updatedAt = value.updatedAt.date
            firstDeferredAt = value.firstDeferredAt?.date
            deferralCount = value.deferralCount
            serviceWaitCount = value.serviceWaitCount
        }
    }
}

/// Adds the speech-service wait count to the work ticket. Lightweight: one
/// defaulted column on one existing entity, the same shape V22 used.
enum LocalLibrarySchemaV24: VersionedSchema {
    static let versionIdentifier = Schema.Version(24, 0, 0)
    static var models: [any PersistentModel.Type] {
        LocalLibrarySchemaV23.models.filter {
            $0 != LocalLibraryCurrentWorkTicketRecord.self
        } + [
            LocalLibrarySchemaV24Models.WorkTicketRecord.self,
        ]
    }
}

enum LocalLibraryV24MigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        LocalLibraryV23MigrationPlan.schemas + [LocalLibrarySchemaV24.self]
    }
    static var stages: [MigrationStage] {
        LocalLibraryV23MigrationPlan.stages + [
            .lightweight(fromVersion: LocalLibrarySchemaV23.self, toVersion: LocalLibrarySchemaV24.self),
        ]
    }
}

typealias LocalLibraryCurrentSchema = LocalLibrarySchemaV24
typealias LocalLibraryCurrentMigrationPlan = LocalLibraryV24MigrationPlan
typealias LocalLibraryCurrentSubscriptionRecord = LocalLibrarySchemaV18Models.PodcastSubscriptionRecord
/// The work-ticket row of the current schema; call sites use this, never a
/// versioned name, so the next schema bump changes one line.
typealias LocalLibraryCurrentWorkTicketRecord = LocalLibrarySchemaV24Models.WorkTicketRecord
