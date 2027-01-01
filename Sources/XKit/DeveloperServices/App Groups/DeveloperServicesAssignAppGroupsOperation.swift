//
//  DeveloperServicesAssignAppGroupsOperation.swift
//  XKit
//
//  Created by Kabir Oberai on 14/10/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation
import DeveloperAPI
import XUtils

public struct DeveloperServicesAssignAppGroupsOperation: DeveloperServicesOperation {

    public let context: SigningContext
    public let groupIDs: [DeveloperServicesAppGroup.GroupID]
    public let appID: Components.Schemas.BundleId
    /// The app's identifier mode: groups follow it (a prefixed app keeps prefixed groups).
    let mode: ProvisioningIdentifiers.Mode
    public let xcodeAuthData: XcodeAuthData

    private let client: DeveloperServicesClient

    init?(
        context: SigningContext,
        groupIDs: [DeveloperServicesAppGroup.GroupID],
        appID: Components.Schemas.BundleId,
        mode: ProvisioningIdentifiers.Mode = .prefixed
    ) {
        self.context = context
        self.groupIDs = groupIDs
        self.appID = appID
        self.mode = mode

        guard case .xcode(let authData) = context.auth else { return nil }
        self.xcodeAuthData = authData

        self.client = DeveloperServicesClient(authData: authData)
    }

    private func fetchAppGroups() async throws -> [DeveloperServicesAppGroup] {
        try await client.send(DeveloperServicesListAppGroupsRequest(
            platform: .iOS, teamID: xcodeAuthData.teamID
        ))
    }

    /// The group as written when registered, else an earlier xtool registration of it
    /// (group.XTL-<id>. from this or another sign-in, matched loosely as xtool always did).
    private func registered(
        _ groupID: DeveloperServicesAppGroup.GroupID,
        in groups: [DeveloperServicesAppGroup]
    ) -> DeveloperServicesAppGroup? {
        let sanitized = ProvisioningIdentifiers.sanitize(groupID: groupID)
        let matches = groups.filter { ProvisioningIdentifiers.sanitize(groupID: $0.groupID) == sanitized }
        if mode == .exact,
           let exact = matches.first(where: { $0.groupID.rawValue == groupID.rawValue }) {
            return exact
        }
        return matches.first(where: { ProvisioningIdentifiers.isPrefixed(groupID: $0.groupID) }) ?? matches.first
    }

    private func getOrCreateAppGroup(
        _ groupID: DeveloperServicesAppGroup.GroupID,
        existingGroups: [DeveloperServicesAppGroup]
    ) async throws -> DeveloperServicesAppGroup {
        if let group = registered(groupID, in: existingGroups) {
            return group
        }
        func create(_ id: DeveloperServicesAppGroup.GroupID, name: String) async throws -> DeveloperServicesAppGroup {
            do {
                return try await client.send(DeveloperServicesAddAppGroupRequest(
                    platform: .iOS,
                    teamID: xcodeAuthData.teamID,
                    name: name,
                    groupID: id
                ))
            } catch let error as DeveloperServicesAPIVersionLegacy.Error {
                // An app and its extensions are registered concurrently and usually share a group, so
                // another operation may have created this one after we fetched `existingGroups`.
                guard let groups = try? await fetchAppGroups(),
                      let group = registered(groupID, in: groups)
                else { throw error }
                return group
            }
        }
        let sanitized = ProvisioningIdentifiers.sanitize(groupID: groupID)
        if mode == .exact, groupID.rawValue.hasPrefix(ProvisioningIdentifiers.groupPrefix) {
            do {
                return try await create(groupID, name: ProvisioningIdentifiers.safeify(identifier: groupID.rawValue))
            } catch {
                // Typically another team owns the group as written: use xtool's prefixed one,
                // and report the first error if that fails too.
                do {
                    return try await create(
                        ProvisioningIdentifiers.groupID(fromSanitized: sanitized, context: context),
                        name: ProvisioningIdentifiers.groupName(fromSanitized: sanitized)
                    )
                } catch _ {
                    throw error
                }
            }
        }
        return try await create(
            ProvisioningIdentifiers.groupID(fromSanitized: sanitized, context: context),
            name: ProvisioningIdentifiers.groupName(fromSanitized: sanitized)
        )
    }

    public func perform() async throws -> [DeveloperServicesAppGroup.GroupID] {
        let existing = try await fetchAppGroups()
        let groups = try await groupIDs.concurrentMap { groupID in
            try await getOrCreateAppGroup(groupID, existingGroups: existing)
        }

        _ = try await client.send(
            DeveloperServicesAssignAppGroupRequest(
                platform: .iOS,
                teamID: xcodeAuthData.teamID,
                appIDID: appID.id,
                groupIDs: groups.map(\.id)
            )
        )

        return groups.map(\.groupID)
    }

}
