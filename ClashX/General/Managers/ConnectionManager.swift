//
//  ConnectionManager.swift
//  ClashX
//
//  Created by yichengchen on 2019/10/28.
//  Copyright © 2019 west2online. All rights reserved.
//

import Cocoa

enum ConnectionManager {
    // Existing flows keep their old route until reconnecting. Opt in explicitly
    // rather than silently changing how a switch applies to existing sessions.
    @UserDefault("keepConnectionsOnRoutingChanges", defaultValue: false)
    static var keepConnectionsOnRoutingChanges: Bool

    static func closeConnectionsAfterProxyChange(for group: String) async {
        guard !keepConnectionsOnRoutingChanges else { return }
        let conns = await ApiRequest.getConnections()
        for conn in conns where conn.chains.contains(group) {
            await ApiRequest.closeConnection(conn.id)
        }
    }

    static func closeConnectionsAfterConfigChange() async {
        guard !keepConnectionsOnRoutingChanges else { return }
        await ApiRequest.closeAllConnection()
    }
}
