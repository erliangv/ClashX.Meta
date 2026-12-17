//
//  LaunchAtLogin.swift
//  ClashX
//
//  Created by CYC on 2018/6/14.
//  Copyright © 2018年 yichengchen. All rights reserved.
//

import Foundation
import RxCocoa
import RxSwift
import ServiceManagement

public class LaunchAtLogin {
    static let shared = LaunchAtLogin()

    private init() {
        isLaunchAtLoginEnabledRelay.accept(isEnabled)
    }

    public var isEnabled: Bool {
        get {
            return LoginServiceKit.isExistLoginItems()
        }
        set {
            if newValue != isEnabled {
                if newValue {
                    LoginServiceKit.addLoginItems()
                } else {
                    LoginServiceKit.removeLoginItems()
                }
            }
            // Registration can fail or require approval; publish the OS state,
            // not the requested value. Re-emit even if the UI must roll back.
            isLaunchAtLoginEnabledRelay.accept(isEnabled)
        }
    }

    var isLaunchAtLoginEnabledRelay = BehaviorRelay<Bool>(value: false)
}
