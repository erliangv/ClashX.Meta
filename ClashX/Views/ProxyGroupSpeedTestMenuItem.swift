//
//  ProxyGroupSpeedTestMenuItem.swift
//  ClashX
//
//  Created by yicheng on 2019/10/15.
//  Copyright © 2019 west2online. All rights reserved.
//

import Carbon
import Cocoa

class ProxyGroupSpeedTestMenuItem: NSMenuItem {
    let proxyGroup: ClashProxy
    let testType: TestType

    init(group: ClashProxy) {
        proxyGroup = group
        if group.type.isAutoGroup {
            testType = .reTest
        } else if group.type == .select {
            testType = .benchmark
        } else {
            testType = .unknown
        }

        super.init(title: NSLocalizedString("Benchmark", comment: ""), action: nil, keyEquivalent: "")
        target = self
        action = #selector(healthCheck)

        switch testType {
        case .benchmark:
            view = ProxyGroupSpeedTestMenuItemView(testType.title)
        case .reTest:
            title = testType.title
        case .unknown:
            assertionFailure()
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc func healthCheck() {
        guard testType == .reTest else { return }
		Task {
			_ = await ProxyHealthCheckManager.shared.getGroupDelay(groupName: proxyGroup.name)
		}
        menu?.cancelTracking()
    }
}

extension ProxyGroupSpeedTestMenuItem: ProxyGroupMenuHighlightDelegate {
    func highlight(item: NSMenuItem?) {
        (view as? ProxyGroupSpeedTestMenuItemView)?.isHighlighted = item == self
    }
}

private class ProxyGroupSpeedTestMenuItemView: MenuItemBaseView {
    private let label: NSTextField
    private var isBenchmarking = false

    init(_ title: String) {
        label = VibrancyTextField(labelWithString: title)
        label.font = type(of: self).labelFont
        label.sizeToFit()
        let rect = NSRect(x: 0, y: 0, width: label.bounds.width + 40, height: 20)
        super.init(frame: rect, autolayout: false)
        addSubview(label)
        label.frame = NSRect(x: 20, y: 0, width: label.bounds.width, height: 20)
        label.textColor = NSColor.labelColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var cells: [NSCell?] {
        return [label.cell]
    }

    override var labels: [NSTextField] {
        return [label]
    }

    override func didClickView() {
        Task { [weak self] in
            await self?.startBenchmark()
        }
    }

    @MainActor
    private func startBenchmark() async {
        guard !isBenchmarking,
              let item = enclosingMenuItem as? ProxyGroupSpeedTestMenuItem else { return }
        let group = item.proxyGroup
        let mode = group.speedtestAble
        let allNames = group.all ?? []
        let independent = !mode.isEmpty && mode.count == allNames.count && mode.allSatisfy {
            if case .proxy = $0 { return true }
            return false
        }

        isBenchmarking = true
        label.stringValue = NSLocalizedString("Testing", comment: "")
        item.isEnabled = false
        setNeedsDisplay()
        defer {
            isBenchmarking = false
            label.stringValue = item.title
            item.isEnabled = true
            setNeedsDisplay()
        }

        Logger.log("Manual benchmark (group) started: \(allNames.count) entries")
        var responded = 0
        defer {
            let status = Task.isCancelled ? "cancelled" : "finished"
            Logger.log("Manual benchmark (group) \(status): \(responded)/\(allNames.count) entries returned delay")
        }

        let testing = NSLocalizedString("Testing", comment: "")
        for name in allNames {
            NotificationCenter.default.post(
                name: .speedTestFinishForProxy, object: nil,
                userInfo: ["proxyName": name, "delay": testing]
            )
        }

        let publish: (String, Int) -> Void = { name, delay in
            if delay > 0 { responded += 1 }
            let text = delay > 0 ? "\(delay) ms" : NSLocalizedString("fail", comment: "")
            NotificationCenter.default.post(
                name: .speedTestFinishForProxy, object: nil,
                userInfo: ["proxyName": name, "delay": text, "rawValue": max(0, delay)]
            )
        }

        if independent {
            await ProxyBenchmark.run(allNames, test: { name in
                await ApiRequest.getProxyDelay(proxyName: name)
            }, onResult: publish)
        } else {
            // Keep Mihomo's existing group semantics for provider and nested groups.
            let delays = await ProxyHealthCheckManager.shared.getGroupDelay(groupName: group.name)
            for name in allNames {
                publish(name, delays[name] ?? 0)
            }
        }
    }
}

extension ProxyGroupSpeedTestMenuItem {
    enum TestType {
        case benchmark
        case reTest
        case unknown

        var title: String {
            switch self {
            case .benchmark: return NSLocalizedString("Benchmark", comment: "")
            case .reTest: return NSLocalizedString("ReTest", comment: "")
            case .unknown: return ""
            }
        }
    }
}
