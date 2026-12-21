import CoreGraphics
import Foundation

var targetPID: pid_t = 0
var matchPopover = false

var i = 1
while i < CommandLine.arguments.count {
    let arg = CommandLine.arguments[i]
    if arg == "--pid", i + 1 < CommandLine.arguments.count {
        targetPID = pid_t(CommandLine.arguments[i + 1]) ?? 0
        i += 2
        continue
    }
    if arg == "--popover" {
        matchPopover = true
        i += 1
        continue
    }
    i += 1
}

guard targetPID > 0 else {
    fputs("Usage: swift scripts/find_window_id.swift --pid <pid> [--popover]\n", stderr)
    exit(2)
}

guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
    fputs("Failed to query CGWindowListCopyWindowInfo\n", stderr)
    exit(1)
}

var bestMatch: (id: UInt32, width: Int, height: Int, area: Int)?

for info in windowList {
    guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == targetPID else {
        continue
    }
    guard let windowID = info[kCGWindowNumber as String] as? UInt32,
          let layer = info[kCGWindowLayer as String] as? Int,
          let boundsDict = info[kCGWindowBounds as String] as? [String: Any] else {
        continue
    }

    let w = Int((boundsDict["Width"] as? Double) ?? 0)
    let h = Int((boundsDict["Height"] as? Double) ?? 0)

    if matchPopover {
        // NSPopover renders above layer 0 with width ~240...380 and height >= 160
        if layer > 0 && (240...380).contains(w) && h >= 160 {
            let area = w * h
            if bestMatch == nil || area > bestMatch!.area {
                bestMatch = (windowID, w, h, area)
            }
        }
    } else {
        // Standard app main window at layer 0 with minimum bounds >= 300x300
        if layer == 0 && w >= 300 && h >= 300 {
            let area = w * h
            if bestMatch == nil || area > bestMatch!.area {
                bestMatch = (windowID, w, h, area)
            }
        }
    }
}

guard let match = bestMatch else {
    fputs("No matching \(matchPopover ? "popover" : "main window") found for pid \(targetPID)\n", stderr)
    exit(1)
}

print("\(match.id) \(match.width) \(match.height)")
