//
//  RemoteConfigModel.swift
//  ClashX
//
//  Created by yicheng on 2019/7/28.
//  Copyright © 2019 west2online. All rights reserved.
//

import Cocoa

class RemoteConfigModel: Codable {
    var url: String
    var name: String
    var updateTime: Date?
    var updating = false
    var isPlaceHolderName = false
    var ageSecretKey: String?
    var userAgent: String?
    var subscriptionUsage: RemoteSubscriptionUsage?

    init(url: String, name: String, updateTime: Date? = nil, ageSecretKey: String? = nil, userAgent: String? = nil) {
        self.url = url
        self.name = name
        self.updateTime = updateTime
        self.ageSecretKey = ageSecretKey
        self.userAgent = userAgent
    }

    private enum CodingKeys: String, CodingKey {
        case url, name, updateTime, ageSecretKey, userAgent, subscriptionUsage
    }

    func displayingTimeString() -> String {
        if updating { return NSLocalizedString("Updating", comment: "") }
        let dateFormater = DateFormatter()
        dateFormater.dateFormat = "MM-dd HH:mm"
        if let date = updateTime {
            return dateFormater.string(from: date)
        }
        return NSLocalizedString("Never", comment: "")
    }
}

extension RemoteConfigModel: Equatable {
    static func == (lhs: RemoteConfigModel, rhs: RemoteConfigModel) -> Bool {
        return lhs.name == rhs.name && lhs.url == rhs.url
    }
}


struct RemoteSubscriptionUsage: Codable, Equatable {
    let used: Int64?
    let total: Int64?
    let expire: Int64?

    static func parse(_ header: String?) -> Self? {
        guard let header else { return nil }
        var values: [String: Int64] = [:]
        for component in header.split(separator: ";") {
            let pair = component.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  let value = Int64(pair[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                  value >= 0 else { continue }
            values[pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = value
        }
        let used: Int64?
        if let upload = values["upload"], let download = values["download"] {
            let (sum, overflow) = upload.addingReportingOverflow(download)
            used = overflow ? nil : sum
        } else {
            used = nil
        }
        let total = values["total"].flatMap { $0 > 0 ? $0 : nil }
        let expire = values["expire"].flatMap { $0 > 0 && $0 <= 253402300799 ? $0 : nil }
        guard used != nil || expire != nil else { return nil }
        return Self(used: used, total: total, expire: expire)
    }
}
