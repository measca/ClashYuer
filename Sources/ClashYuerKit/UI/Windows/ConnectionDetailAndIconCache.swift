import AppKit
import SwiftUI

// MARK: - Window-Scoped Process Icon Resolver & Thumbnail Cache

enum ConnectionProcessVisual {
    case appIcon(NSImage)
    case symbol(String)
}

@MainActor
final class ConnectionProcessIconCache {
    static let maxCachedEntries = 128
    static let maxCachedBundles = 64

    private nonisolated static let knownCLITools: Set<String> = [
        "curl", "wget", "git", "git-remote-http", "git-remote-https", "ssh", "scp", "sftp", "rsync",
        "node", "bun", "deno", "python", "python3", "pip", "pip3", "uv", "ruby", "go", "cargo",
        "rustc", "swift", "swift-package", "xcodebuild", "xcrun", "npm", "pnpm", "yarn", "brew",
        "docker", "kubectl", "helm", "terraform", "gh", "zsh", "bash", "fish", "sh", "tmux",
        "nvim", "vim", "claude", "codex", "gemini", "aria2c", "ffmpeg", "ffprobe", "yt-dlp",
    ]

    private var visualByKey: [String: ConnectionProcessVisual] = [:]
    private var bundleIconByPath: [String: NSImage] = [:]
    private var symbolImageByKey: [String: NSImage] = [:]
    private var runningAppBundlesByName: [String: String] = [:]
    private var lastRunningAppsScanAt: ContinuousClock.Instant?

    func removeAll() {
        visualByKey.removeAll(keepingCapacity: false)
        bundleIconByPath.removeAll(keepingCapacity: false)
        symbolImageByKey.removeAll(keepingCapacity: false)
        runningAppBundlesByName.removeAll(keepingCapacity: false)
        lastRunningAppsScanAt = nil
    }

    func resolve(for item: ConnectionItem) -> ConnectionProcessVisual {
        resolve(process: item.process, processPath: item.processPath)
    }

    func resolve(process: String, processPath: String) -> ConnectionProcessVisual {
        if process.isEmpty && processPath.isEmpty { return .symbol("globe") }
        let key = !processPath.isEmpty ? "p:\(processPath)" : "n:\(process)"
        if let hit = visualByKey[key] { return hit }
        if visualByKey.count >= Self.maxCachedEntries { visualByKey.removeAll(keepingCapacity: true) }

        let candidateBundlePath =
            Self.enclosingAppBundlePath(for: processPath)
            ?? (processPath.isEmpty ? lookupRunningAppBundlePath(forProcessName: process) : nil)
        let visual: ConnectionProcessVisual =
            if let bundlePath = candidateBundlePath, let icon = loadBundleThumbnail(at: bundlePath) {
                .appIcon(icon)
            } else {
                .symbol(Self.fallbackSymbol(process: process, processPath: processPath))
            }
        visualByKey[key] = visual
        return visual
    }

    func symbolImage(named name: String, pointSize: CGFloat = 12) -> NSImage? {
        let key = "\(name):\(Int(pointSize))"
        if let cached = symbolImageByKey[key] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        guard
            let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        else { return nil }
        img.isTemplate = true
        symbolImageByKey[key] = img
        return img
    }

    func loadBundleThumbnail(at bundlePath: String) -> NSImage? {
        if let cached = bundleIconByPath[bundlePath] { return cached }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundlePath, isDirectory: &isDir), isDir.boolValue,
            let thumb = Self.makeThumbnail(
                from: NSWorkspace.shared.icon(forFile: bundlePath), pointSize: 32, scale: 2)
        else { return nil }
        if bundleIconByPath.count >= Self.maxCachedBundles {
            bundleIconByPath.removeAll(keepingCapacity: true)
        }
        bundleIconByPath[bundlePath] = thumb
        return thumb
    }

    private func lookupRunningAppBundlePath(forProcessName process: String) -> String? {
        let now = ContinuousClock.now
        if lastRunningAppsScanAt == nil || lastRunningAppsScanAt!.duration(to: now) >= .seconds(5) {
            lastRunningAppsScanAt = now
            runningAppBundlesByName.removeAll(keepingCapacity: true)
            for app in NSWorkspace.shared.runningApplications {
                guard let bundleURL = app.bundleURL,
                    let bundlePath = Self.enclosingAppBundlePath(for: bundleURL.path)
                else { continue }
                for raw in [
                    bundleURL.deletingPathExtension().lastPathComponent,
                    app.executableURL?.lastPathComponent,
                    app.localizedName,
                ] {
                    if let key = raw?.lowercased(), !key.isEmpty, runningAppBundlesByName[key] == nil {
                        runningAppBundlesByName[key] = bundlePath
                    }
                }
            }
        }
        let lowered = process.lowercased()
        if let direct = runningAppBundlesByName[lowered] { return direct }
        if let helperRange = lowered.range(of: " helper") {
            let base = String(lowered[..<helperRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !base.isEmpty, let match = runningAppBundlesByName[base] { return match }
        }
        return nil
    }

    nonisolated static func enclosingAppBundlePath(for processPath: String) -> String? {
        guard processPath.hasPrefix("/"), !processPath.utf8.contains(0) else { return nil }
        var searchStart = processPath.index(after: processPath.startIndex)
        while searchStart < processPath.endIndex {
            let segEnd = processPath[searchStart...].firstIndex(of: "/") ?? processPath.endIndex
            let segment = processPath[searchStart..<segEnd]
            if segment.count > 4,
                segment.range(of: ".app", options: [.caseInsensitive, .anchored, .backwards]) != nil
            {
                return String(processPath[..<segEnd])
            }
            guard segEnd < processPath.endIndex else { break }
            searchStart = processPath.index(after: segEnd)
        }
        return nil
    }

    nonisolated static func fallbackSymbol(process: String, processPath: String) -> String {
        let fallbackName = processPath.split(separator: "/").last.map(String.init) ?? ""
        let name = (!process.isEmpty ? process : fallbackName).lowercased()
        let path = processPath.lowercased()
        if name.isEmpty && path.isEmpty { return "globe" }
        if name == "cloudd" || name == "bird" || name.contains("icloud") { return "icloud" }
        if [
            "mdnsresponder", "mdnsresponderhelper", "configd", "nehelper", "nesessionmanager",
            "symptomsd", "networkserviceproxy",
        ].contains(name) {
            return "network"
        }
        if ["trustd", "ocspd", "securityd", "transparencyd"].contains(name) { return "checkmark.shield" }
        if name == "apsd" { return "bell" }
        if name.contains("webkit.networking") || name.contains("webkit.webcontent") || name.contains("safari")
        {
            return "globe"
        }
        if knownCLITools.contains(name)
            || ["/usr/bin/", "/bin/", "/opt/homebrew/", "/usr/local/"].contains(where: path.hasPrefix)
            || ["/.cargo/", "/.nvm/", "/.pyenv/", "/cellar/"].contains(where: path.contains)
        {
            return "terminal"
        }
        if ["/system/", "/usr/libexec/", "/usr/sbin/", "/library/apple/"].contains(where: path.hasPrefix)
            || name.hasPrefix("com.apple.")
        {
            return "gearshape"
        }
        return "app.dashed"
    }

    static func makeThumbnail(from source: NSImage, pointSize: CGFloat = 32, scale: CGFloat = 2) -> NSImage? {
        let pixelSize = max(16, Int((pointSize * scale).rounded()))
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let ctx = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let canvas = NSRect(x: 0, y: 0, width: CGFloat(pixelSize), height: CGFloat(pixelSize))
        NSColor.clear.set()
        canvas.fill(using: .copy)
        source.draw(
            in: canvas, from: .zero, operation: .sourceOver, fraction: 1.0,
            respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()
        let logical = NSSize(width: pointSize, height: pointSize)
        rep.size = logical
        let thumbnail = NSImage(size: logical)
        thumbnail.addRepresentation(rep)
        return thumbnail
    }
}

// MARK: - Connection Detail Sheet

@MainActor
struct ConnectionDetailSheet: View {
    let record: TrackedConnection
    let iconCache: ConnectionProcessIconCache
    let language: AppLanguage
    let onCopy: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var copyFeedback = TransientKeyedFeedback<String>()

    private func t(_ zh: String, _ en: String) -> String { L10n.tr(language, zh, en) }

    var body: some View {
        let conn = record.item
        let procName = conn.displayProcess
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Group {
                    switch iconCache.resolve(for: conn) {
                    case .appIcon(let image):
                        Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                            .frame(width: 32, height: 32)
                    case .symbol(let symbolName):
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
                            )
                            .frame(width: 26, height: 26)
                            .overlay {
                                Image(systemName: symbolName).font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 32, height: 32)
                    }
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(t("连接详情", "Connection Details")).font(.system(size: 15, weight: .semibold))
                    Text(conn.displayDestination).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(t("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider().opacity(0.5)

            Form {
                Section(t("概览", "Overview")) {
                    detailField(t("连接 ID", "ID"), conn.id)
                    detailField(
                        t("状态", "State"), record.endedAt == nil ? t("活动中", "Active") : t("已结束", "Ended"))
                    detailField(t("开始时间", "Started"), conn.startTime.formatted())
                    if let ended = record.endedAt { detailField(t("结束时间", "Ended"), ended.formatted()) }
                    detailField(
                        t("协议", "Protocol"),
                        [conn.type, conn.network.uppercased()].filter { !$0.isEmpty }.joined(separator: " · ")
                    )
                    detailField(t("上传", "Upload"), L10n.formatBytes(conn.uploadBytes))
                    detailField(t("下载", "Download"), L10n.formatBytes(conn.downloadBytes))
                }

                Section(t("路由", "Routing")) {
                    detailField(
                        t("规则", "Rule"), conn.rule,
                        ruleSnippet: conn.rulePayload.isEmpty ? nil : "\(conn.rule),\(conn.rulePayload),PROXY"
                    )
                    if !conn.rulePayload.isEmpty { detailField(t("匹配值", "Payload"), conn.rulePayload) }
                    detailField(t("链路", "Chain"), record.chainText)
                }

                Section(t("端点", "Endpoints")) {
                    detailField(
                        t("主机", "Host"), conn.host,
                        ruleSnippet: conn.host.isEmpty ? nil : "DOMAIN,\(conn.host),PROXY")
                    let ipRule =
                        conn.destinationIP.isEmpty
                        ? nil
                        : (conn.destinationIP.contains(":")
                            ? "IP-CIDR6,\(conn.destinationIP)/128,PROXY"
                            : "IP-CIDR,\(conn.destinationIP)/32,PROXY")
                    detailField(t("目标 IP", "Dest IP"), conn.destinationIP, ruleSnippet: ipRule)
                    detailField(t("目标端口", "Dest Port"), conn.destinationPort)
                    detailField(t("来源 IP", "Source IP"), conn.sourceIP)
                    detailField(t("来源端口", "Source Port"), conn.sourcePort)
                }

                Section(t("进程", "Process")) {
                    detailField(
                        t("进程名", "Process"), procName,
                        ruleSnippet: procName.isEmpty ? nil : "PROCESS-NAME,\(procName),PROXY")
                    detailField(
                        t("进程路径", "Path"), conn.processPath,
                        ruleSnippet: conn.processPath.isEmpty ? nil : "PROCESS-PATH,\(conn.processPath),PROXY"
                    )
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(
            width: NativeSheetGeometry.connectionDetail.width,
            height: NativeSheetGeometry.connectionDetail.height
        )
        .background(Color(nsColor: .textBackgroundColor))
        .onDisappear { copyFeedback.cancelAll() }
    }

    private func detailField(_ title: String, _ value: String, ruleSnippet: String? = nil) -> some View {
        let isCopied = copyFeedback.isActive(title)
        return HStack(alignment: .top, spacing: 14) {
            Text(title).frame(width: 82, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            AnchoredMenu {
                var items: [NativeMenuEntry] = [
                    .action(t("复制内容", "Copy Value"), enabled: !value.isEmpty) {
                        onCopy(value)
                        copyFeedback.trigger(title)
                    }
                ]
                if let ruleSnippet {
                    items.append(
                        .action(t("复制为规则", "Copy as Rule")) {
                            onCopy(ruleSnippet)
                            copyFeedback.trigger(title)
                        })
                }
                return items
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(WindowActionStyle(confirmed: isCopied, minWidth: 26, height: 22, inset: 0))
            .disabled(value.isEmpty)
        }
        .font(.system(size: 12))
    }
}
