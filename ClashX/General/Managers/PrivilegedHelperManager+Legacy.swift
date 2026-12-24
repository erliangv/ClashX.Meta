//
//  PrivilegedHelperManager+Legacy.swift
//  ClashX
//
//  Created by yicheng 2020/4/22.
//  Copyright © 2020 west2online. All rights reserved.
//

import Cocoa

extension PrivilegedHelperManager {
    func getInstallScript() -> String {
        let appPath = "'" + Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let bash = """
        #!/bin/bash
        set -e

        appPath=\(appPath)
        # Pin the approved client before changing the installed daemon. For
        # ad-hoc builds the designated requirement contains its code hash;
        # Developer ID builds retain their signer-based requirement.
        /usr/bin/codesign --verify --strict "$appPath"
        dr=$(/usr/bin/codesign -d -r- "$appPath" 2>&1 | /usr/bin/sed -n 's/^#* *designated => //p')
        test -n "$dr"
        for arch in arm64 x86_64; do
            other=$(/usr/bin/codesign -d -r- --arch "$arch" "$appPath" 2>&1 | /usr/bin/sed -n 's/^#* *designated => //p')
            if [ -n "$other" ] && [ "$other" != "$dr" ]; then
                dr="($dr) or ($other)"
            fi
        done
        requirement='identifier "com.metacubex.ClashX.meta" and ('"$dr"')'
        /usr/bin/codesign --verify --strict --all-architectures -R="$requirement" "$appPath"

        plistPath=/Library/LaunchDaemons/\(PrivilegedHelperManager.machServiceName).plist
        rm -rf /Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)
        if [ -e ${plistPath} ]; then
        launchctl unload -w ${plistPath}
        rm ${plistPath}
        fi
        launchctl remove \(PrivilegedHelperManager.machServiceName) || true

        mkdir -p /Library/PrivilegedHelperTools/
        rm -f /Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)

        cp "$appPath/Contents/Library/LaunchServices/\(PrivilegedHelperManager.machServiceName)" "/Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)"

        echo '
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        <key>Label</key>
        <string>\(PrivilegedHelperManager.machServiceName)</string>
        <key>MachServices</key>
        <dict>
        <key>\(PrivilegedHelperManager.machServiceName)</key>
        <true/>
        </dict>
        <key>Program</key>
        <string>/Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)</string>
        <key>ProgramArguments</key>
        <array>
        <string>/Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)</string>
        </array>
        </dict>
        </plist>
        ' > ${plistPath}

        /usr/bin/plutil -insert EnvironmentVariables -xml '<dict/>' "$plistPath"
        /usr/bin/plutil -insert EnvironmentVariables.CLASHX_HELPER_CLIENT_REQUIREMENT -string "$requirement" "$plistPath"
        /bin/chmod 644 "$plistPath"
        launchctl load -w ${plistPath}
        """
        return bash
    }

    @discardableResult
    func runScriptWithRootPermission(script: String) -> Bool {
        let tmpPath = FileManager.default.temporaryDirectory.appendingPathComponent(NSUUID().uuidString).appendingPathExtension("sh")
        defer { try? FileManager.default.removeItem(at: tmpPath) }
        do {
            try script.write(to: tmpPath, atomically: true, encoding: .utf8)
            let appleScriptStr = "do shell script \"bash \(tmpPath.path) \" with administrator privileges"
            let appleScript = NSAppleScript(source: appleScriptStr)
            var dict: NSDictionary?
            if appleScript?.executeAndReturnError(&dict) == nil {
                Logger.log("apple script failed")
            } else {
                Logger.log("apple script result: \(String(describing: dict))")
                return true
            }
        } catch let err {
            Logger.log("legacyInstallHelper create script fail: \(err)")
        }
        return false
    }

    func legacyInstallHelper() async -> Bool {
        guard runScriptWithRootPermission(script: getInstallScript()) else { return false }
        resetHelper(invalidate: true)
        try? await Task.sleep(seconds: 1)
        return true
    }

    func removeInstallHelper() async {
        let script = """
        /bin/launchctl remove \(PrivilegedHelperManager.machServiceName) || true
        /usr/bin/killall -u root -9 \(PrivilegedHelperManager.machServiceName)
        /bin/rm -rf /Library/LaunchDaemons/\(PrivilegedHelperManager.machServiceName).plist
        /bin/rm -rf /Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)
        """

        runScriptWithRootPermission(script: script)
        resetHelper(invalidate: true)
        try? await Task.sleep(seconds: 5)
    }
}
