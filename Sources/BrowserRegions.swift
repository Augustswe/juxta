import AppKit
import ApplicationServices
import ScreenCaptureKit

struct BrowserRegion {
    /// CG 全局坐标（主屏左上角为原点）。
    let frame: CGRect
    let title: String
}

/// 通过浏览器的辅助功能结构把窗口拆成标签栏、地址栏、书签栏、信息栏和网页内容等区域。
enum BrowserRegionDetector {
    private static let browserBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.google.Chromium",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "company.thebrowser.Browser",
        "com.kagi.kagimacOS", "ai.perplexity.comet",
    ]

    static func regions(for window: SCWindow) -> [BrowserRegion]? {
        guard let owner = window.owningApplication else { return nil }
        return regions(
            pid: owner.processID,
            bundleID: owner.bundleIdentifier,
            frame: window.frame,
            title: window.title ?? ""
        )
    }

    static func regions(pid: pid_t, bundleID: String, frame: CGRect, title rawTitle: String) -> [BrowserRegion]? {
        guard isBrowserBundle(bundleID), AXIsProcessTrusted() else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &raw) == .success,
              let axWindows = raw as? [AXUIElement] else { return nil }

        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var best: (element: AXUIElement, score: CGFloat)?
        for axWindow in axWindows {
            guard let axFrame = frameOf(axWindow) else { continue }
            let distance = abs(axFrame.minX - frame.minX) + abs(axFrame.minY - frame.minY)
                + abs(axFrame.width - frame.width) + abs(axFrame.height - frame.height)
            guard distance <= 16 else { continue }
            let axTitle = stringAttribute(axWindow, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let titlePenalty: CGFloat = (!title.isEmpty && !axTitle.isEmpty && axTitle != title) ? 100 : 0
            let score = distance + titlePenalty
            if best == nil || score < best!.score {
                best = (axWindow, score)
            }
        }
        guard let axWindow = best?.element else { return nil }
        let scan = scanWindow(axWindow, rootFrame: frame)
        let result = makeRegions(windowFrame: frame, scan: scan)
        return result.isEmpty ? nil : result
    }

    static func isBrowserBundle(_ bundleID: String) -> Bool {
        if browserBundleIDs.contains(bundleID) { return true }
        let lower = bundleID.lowercased()
        guard !lower.contains("helper") else { return false }
        return lower.contains("chrome") || lower.contains("edgemac") || lower.contains("firefox")
            || lower.contains("brave") || lower.contains("vivaldi") || lower.contains("opera")
    }

    private struct Scan {
        var webArea: CGRect?
        var scrollArea: CGRect?
        var hasTabGroup = false
        var toolbars: [(CGRect, String)] = []
        var infoBars: [CGRect] = []
    }

    private static func scanWindow(_ root: AXUIElement, rootFrame: CGRect) -> Scan {
        var result = Scan()
        var visited = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard visited < 400, depth < 12 else { return }
            visited += 1
            let role = stringAttribute(element, kAXRoleAttribute)
            let subrole = stringAttribute(element, kAXSubroleAttribute)
            let title = stringAttribute(element, kAXTitleAttribute)
            let description = stringAttribute(element, kAXDescriptionAttribute)
            let frame = frameOf(element)

            if role == "AXWebArea" {
                if let frame, frame.width > 50, frame.height > 50 {
                    result.webArea = result.webArea.map { $0.union(frame) } ?? frame
                }
                return
            }
            if role == kAXScrollAreaRole, let frame, frame.width >= rootFrame.width * 0.4, frame.height > 80 {
                result.scrollArea = result.scrollArea.map { $0.union(frame) } ?? frame
            }
            if role == kAXTabGroupRole {
                if let frame, frame.width > 40, frame.height > 10 {
                    result.hasTabGroup = true
                }
                return
            }
            if role == kAXToolbarRole, let frame {
                let inside = frame.midX >= rootFrame.minX && frame.midX <= rootFrame.maxX
                    && frame.midY >= rootFrame.minY && frame.midY <= rootFrame.maxY
                if inside, frame.width >= rootFrame.width * 0.55, frame.height >= 16, frame.height <= 140 {
                    let label = (title + " " + description).trimmingCharacters(in: .whitespaces)
                    result.toolbars.append((frame, label))
                }
            }
            if (role == kAXGroupRole || role == "AXApplicationGroup"), let frame {
                let text = title + " " + description
                if text.contains("信息栏") || subrole == "AXApplicationAlertDialog" {
                    if frame.width >= rootFrame.width * 0.5, frame.height >= 16, frame.height <= 140,
                       frame.midY >= rootFrame.minY, frame.midY <= rootFrame.maxY {
                        result.infoBars.append(frame)
                    }
                }
            }
            for child in childrenOf(element) {
                walk(child, depth + 1)
            }
        }
        walk(root, 0)
        return result
    }

    private static func makeRegions(windowFrame: CGRect, scan: Scan) -> [BrowserRegion] {
        guard let webRaw = scan.webArea ?? scan.scrollArea else { return [] }
        let web = webRaw.intersection(windowFrame)
        guard web.width > 80, web.height > 60 else { return [] }

        var result: [BrowserRegion] = []
        var bands: [(CGRect, String)] = []
        var seenFrames: [CGRect] = []
        for (frame, label) in scan.toolbars {
            if seenFrames.contains(where: { abs($0.minY - frame.minY) < 2 && abs($0.height - frame.height) < 2 }) {
                continue
            }
            seenFrames.append(frame)
            let title: String
            if label.contains("书签") {
                title = "书签栏"
            } else if label.contains("地址") || label.contains("搜索") {
                title = "地址栏"
            } else {
                title = bands.isEmpty ? "地址栏" : "工具栏"
            }
            bands.append((frame, title))
        }
        if let info = scan.infoBars.max(by: { $0.height < $1.height }) {
            bands.append((info, "信息栏"))
        }
        bands.sort { $0.0.minY < $1.0.minY }

        let topEnd = min(web.minY, windowFrame.maxY)
        var currentY = windowFrame.minY
        var usedTitles: [String: Int] = [:]

        func addBand(_ rect: CGRect, _ title: String) {
            let clipped = rect.intersection(windowFrame)
            guard clipped.width > 8, clipped.height >= 8, clipped.minY < topEnd else { return }
            let clamped = CGRect(
                x: clipped.minX,
                y: clipped.minY,
                width: clipped.width,
                height: min(clipped.maxY, topEnd) - clipped.minY
            )
            guard clamped.height >= 8 else { return }
            var name = title
            if let count = usedTitles[title] {
                usedTitles[title] = count + 1
                name = "\(title)\(count + 1)"
            } else {
                usedTitles[title] = 1
            }
            result.append(BrowserRegion(frame: clamped, title: name))
        }

        for (rawBand, title) in bands {
            let band = rawBand.intersection(windowFrame)
            guard band.height >= 8, band.minY < topEnd else { continue }
            let startY = max(band.minY, currentY)
            if startY - currentY >= 8 {
                let gap = CGRect(x: windowFrame.minX, y: currentY, width: windowFrame.width, height: startY - currentY)
                addBand(gap, currentY <= windowFrame.minY + 1 ? (scan.hasTabGroup ? "标签栏" : "顶部栏") : "工具栏")
            }
            if band.maxY > startY {
                addBand(
                    CGRect(x: windowFrame.minX, y: startY, width: windowFrame.width, height: min(band.maxY, topEnd) - startY),
                    title
                )
                currentY = max(currentY, min(band.maxY, topEnd))
            }
        }
        if topEnd - currentY >= 8 {
            addBand(
                CGRect(x: windowFrame.minX, y: currentY, width: windowFrame.width, height: topEnd - currentY),
                scan.hasTabGroup ? "标签栏" : "顶部栏"
            )
        }

        result.append(BrowserRegion(frame: web, title: "网页内容"))
        if web.minX - windowFrame.minX >= 8 {
            result.append(BrowserRegion(
                frame: CGRect(x: windowFrame.minX, y: web.minY, width: web.minX - windowFrame.minX, height: web.height),
                title: "侧边栏"
            ))
        }
        if windowFrame.maxX - web.maxX >= 8 {
            result.append(BrowserRegion(
                frame: CGRect(x: web.maxX, y: web.minY, width: windowFrame.maxX - web.maxX, height: web.height),
                title: "侧边栏"
            ))
        }
        if windowFrame.maxY - web.maxY >= 8 {
            result.append(BrowserRegion(
                frame: CGRect(x: windowFrame.minX, y: web.maxY, width: windowFrame.width, height: windowFrame.maxY - web.maxY),
                title: "页面底部"
            ))
        }
        return result
    }

    private static func frameOf(_ element: AXUIElement) -> CGRect? {
        var rawPosition: CFTypeRef?
        var rawSize: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &rawPosition) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &rawSize) == .success,
              let rawPosition, let rawSize else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &point),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return "" }
        return raw as? String ?? ""
    }

    private static func childrenOf(_ element: AXUIElement) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw) == .success else { return [] }
        return raw as? [AXUIElement] ?? []
    }
}
