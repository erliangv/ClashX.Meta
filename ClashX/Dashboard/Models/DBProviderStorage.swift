//
//  DBProviderStorage.swift
//  ClashX Dashboard
//
//

import Cocoa
import SwiftUI

class DBProviderStorage: ObservableObject {
	@Published var proxyProviders = [DBProxyProvider]()
	@Published var ruleProviders = [DBRuleProvider]()

	init() {}
	
}

class DBProxyProvider: ObservableObject, Identifiable {
	let id = UUID().uuidString
	
	@Published var name: ClashProviderName
	@Published var proxies: [DBProxy]
	@Published var type: ClashProvider.ProviderType
	@Published var vehicleType: ClashProviderVehicleType

	@Published var trafficInfo: String
	@Published var trafficPercentage: String
	@Published var expireDate: String
	@Published var updatedAt: String
	@Published var subscriptionUsage: SubscriptionUsage?

	init(provider: ClashProvider) {
		name = provider.name
		proxies = provider.proxies.map(DBProxy.init)
		type = provider.type
		vehicleType = provider.vehicleType
		let usage = SubscriptionUsage(info: provider.subscriptionInfo)
		subscriptionUsage = usage
		
		if let info = provider.subscriptionInfo {
            if let usage {
                trafficInfo = "\(usage.usedText) / \(usage.totalText) ( \(usage.percentText) )"
                trafficPercentage = usage.percentText
            } else {
                trafficInfo = info.usedBytes.map(ByteFormat.quota) ?? "—"
                trafficPercentage = "—"
            }

            if let expire = info.expire, expire > 0 {
				let eDate = Date(timeIntervalSince1970: TimeInterval(expire))
				if #available(macOS 12.0, *) {
					expireDate = String(format: NSLocalizedString("Expire: %@", comment: ""), eDate.formatted())
				} else {
					let dateFormatter = DateFormatter()
					dateFormatter.dateStyle = .short
					dateFormatter.timeStyle = .short
					expireDate = String(format: NSLocalizedString("Expire: %@", comment: ""), dateFormatter.string(from: eDate))
				}
            } else if info.expire == 0 {
                expireDate = String(format: NSLocalizedString("Expire: %@", comment: ""), NSLocalizedString("none", comment: ""))
            } else {
                expireDate = ""
            }

		} else {
			trafficInfo = ""
			expireDate = ""
			trafficPercentage = "—"
		}
		
        self.updatedAt = DashboardFormatters.providerUpdateText(for: provider.updatedAt)
	}
	
	func updateInfo(_ new: DBProxyProvider) {
		proxies = new.proxies
		updatedAt = new.updatedAt
		expireDate = new.expireDate
		trafficInfo = new.trafficInfo
		trafficPercentage = new.trafficPercentage
		subscriptionUsage = new.subscriptionUsage
	}
}

// Normalized subscription usage; nil when data is missing or non-standard
// (mihomo passes through unparsable or negative userinfo values).
struct SubscriptionUsage: Equatable {
	let usedText: String
	let totalText: String
	let percentText: String
	let ratio: CGFloat

	init?(info: ClashProviderSubInfo?) {
		guard let info, let used = info.usedBytes, info.total > 0 else { return nil }

		usedText = ByteFormat.quota(used)
		totalText = ByteFormat.quota(info.total)
		ratio = min(CGFloat(used) / CGFloat(info.total), 1)
		let percent = Double(used) / Double(info.total) * 100
		percentText = String(format: "%.0f%%", percent)
	}
}

class DBRuleProvider: ObservableObject, Identifiable {
	let id: String
	
	@Published var name: ClashProviderName
	@Published var ruleCount: Int
	@Published var behavior: String
	@Published var type: String
    @Published var vehicleType: ClashProviderVehicleType
	@Published var updatedAt: Date
	
	init(provider: ClashRuleProvider) {
		id = UUID().uuidString
		
		name = provider.name
		ruleCount = provider.ruleCount
		behavior = provider.behavior
		type = provider.type
        vehicleType = provider.vehicleType
		updatedAt = provider.updatedAt
	}
}
