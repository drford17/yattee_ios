//
//  ForkDefaults.swift
//  Yattee
//
//  Defaults for the drford17 fork: pre-fills the self-hosted Yattee Server on dove.
//

import Foundation

enum ForkDefaults {
    /// Yattee Server on dove, reached over NetBird.
    static let serverURL = "http://100.113.237.133:8089"

    /// HTTP Basic Auth user for the Yattee Server.
    static let serverUsername = "dford"

    /// iCloud sync (CloudKit) is off: the fork has no iCloud container.
    static let cloudKitEnabled = false
}
