import SwiftUI
import WebKit
import StoreKit
import UIKit
import UserNotifications
import LocalAuthentication
import CoreHaptics

@main
struct PocketApp: App {
    var body: some Scene {
        WindowGroup {
            AppScreen()
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                // PageContainer moves the page above the keyboard itself; SwiftUI must not shrink it a second time.
                .ignoresSafeArea(.keyboard)
                // The page's own colour behind everything, including the strip iPhone Duo keeps for its camera.
                .background(Color("LaunchBackground").ignoresSafeArea())
        }
    }
}

struct AppScreen: UIViewRepresentable {
    func makeCoordinator() -> Host { Host() }
    func makeUIView(context: Context) -> PageContainer {
        let configuration = WKWebViewConfiguration()
        if let bytes = try? JSONEncoder().encode(Bundle.main.preferredLocalizations + Locale.preferredLanguages), let literal = String(data:bytes,encoding:.utf8) {
            configuration.userContentController.addUserScript(WKUserScript(source:"window.partySystemLanguages="+literal,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        }
        UNUserNotificationCenter.current().delegate = context.coordinator
        if let address = Bundle.main.object(forInfoDictionaryKey: "PublicPrivacyURL") as? String,
           let url = URL(string: address), url.scheme == "https",
           let data = try? JSONEncoder().encode(address), let literal = String(data: data, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(source: "window.publicPrivacyURL = " + literal, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // Settings shows the real version and build, e.g. "1.0.0 (2)".
        let info = Bundle.main.infoDictionary
        if let data = try? JSONEncoder().encode(Host.versionLabel(short: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String)),
           let literal = String(data: data, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(source: "window.appVersion = " + literal, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // The savings counter shows money in the currency of the person's region.
        if let code = Locale.current.currency?.identifier, let data = try? JSONEncoder().encode(code), let literal = String(data: data, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(source: "window.appCurrency = " + literal, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.userContentController.add(context.coordinator, name: "appHost")
        configuration.userContentController.add(context.coordinator.haptics, name: "haptic")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        // An app screen, not a document: no rubber band of the whole page. Lists keep their own bounce inside the page.
        web.scrollView.bounces = false
        web.scrollView.alwaysBounceVertical = false
        web.scrollView.alwaysBounceHorizontal = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        // An app, not a web page: no link previews on a long press, and no white flash before the page paints.
        web.allowsLinkPreview = false
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        context.coordinator.web = web
        if let page = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(page, allowingReadAccessTo: page)
        }
        context.coordinator.listen()
        return PageContainer(page: web)
    }
    func updateUIView(_ container: PageContainer, context: Context) {}
    static func dismantleUIView(_ container: PageContainer, coordinator: Host) {
        coordinator.listener?.cancel()
        coordinator.promotions?.cancel()
        container.page.configuration.userContentController.removeScriptMessageHandler(forName: "appHost")
        container.page.configuration.userContentController.removeScriptMessageHandler(forName: "haptic")
    }
}

/// Holds the page full screen and keeps it clear of what the hardware covers on iPhone Duo (iOS 27.1 and later):
/// the outer front camera, the inner one while it is in use, and the fold when the device is partly folded.
/// On other iPhones and on iPad nothing changes: their camera and Dynamic Island lie in the safe area,
/// which the page already keeps clear of. Apple: UIView.reservedRegions(kind:options:), read in updateConstraints().
final class PageContainer: UIView {
    let page: WKWebView
    /// top, left, bottom (at most this far down), right.
    private var edges: [NSLayoutConstraint] = []
    /// Pulls the bottom edge down to its place whenever the keyboard is not in the way.
    private var bottomFit: NSLayoutConstraint!
    private var pinned: NSKeyValueObservation?
    private var lastSize: CGSize = .zero
    /// Under the page only until it has drawn its own launch picture.
    private(set) var launchLogo: UIImageView?

    func dropLaunchLogo() {
        launchLogo?.removeFromSuperview()
        launchLogo = nil
    }

    init(page: WKWebView) {
        self.page = page
        super.init(frame: .zero)
        backgroundColor = UIColor(named: "LaunchBackground")
        // The launch screen's tile stays in place until the page paints the same tile over it,
        // so opening the app is one continuous picture instead of a blink.
        if let tile = UIImage(named: "LaunchLogo") {
            let logo = UIImageView(image: tile)
            logo.translatesAutoresizingMaskIntoConstraints = false
            addSubview(logo)
            NSLayoutConstraint.activate([logo.centerXAnchor.constraint(equalTo: centerXAnchor), logo.centerYAnchor.constraint(equalTo: centerYAnchor)])
            launchLogo = logo
        }
        page.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page)
        edges = [
            page.topAnchor.constraint(equalTo: topAnchor),
            page.leftAnchor.constraint(equalTo: leftAnchor),
            bottomAnchor.constraint(greaterThanOrEqualTo: page.bottomAnchor),
            rightAnchor.constraint(equalTo: page.rightAnchor),
        ]
        bottomFit = bottomAnchor.constraint(equalTo: page.bottomAnchor)
        bottomFit.priority = .defaultHigh
        // The keyboard shortens the page instead of covering it, like a native screen: a sheet with a text field
        // rises above the keyboard and its buttons stay where the finger expects them.
        keyboardLayoutGuide.usesBottomSafeArea = false
        let aboveKeyboard = keyboardLayoutGuide.topAnchor.constraint(greaterThanOrEqualTo: page.bottomAnchor)
        NSLayoutConstraint.activate(edges + [bottomFit, aboveKeyboard])
        // The page scrolls inside its own containers. The outer web scroll view never moves, so a focused field
        // or the keyboard cannot shift the whole screen under the status bar.
        pinned = page.scrollView.observe(\.contentOffset, options: [.new]) { scroll, _ in
            MainActor.assumeIsolated {
                if scroll.contentOffset != .zero { scroll.contentOffset = .zero }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The clearances depend on the size too: rotating, opening, folding, Split View.
        if bounds.size != lastSize {
            lastSize = bounds.size
            setNeedsUpdateConstraints()
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsUpdateConstraints()
    }

    override func updateConstraints() {
        var clear = UIEdgeInsets.zero
        if #available(iOS 27.1, *) {
            // Reading the regions here makes UIKit run this again whenever they change.
            let covers = reservedRegions(kind: .occlusion).map(\.frame)
            let folds = reservedRegions(kind: .division).map(\.frame)
            clear = PageContainer.clearance(covers: covers, folds: folds, bounds: bounds, safe: safeAreaInsets)
        }
        edges[0].constant = clear.top
        edges[1].constant = clear.left
        edges[2].constant = clear.bottom
        bottomFit.constant = clear.bottom
        edges[3].constant = clear.right
        super.updateConstraints()
    }

    /// How far to keep the page from each edge.
    /// A covered area (a camera) that reaches into the safe part of the screen is cleared from the edge that costs
    /// the least screen. With a fold, the page keeps to one side of it: the upper part in the laptop pose (it faces
    /// the players), the bigger part in the book pose (the trailing one when both are equal).
    static func clearance(covers: [CGRect], folds: [CGRect], bounds b: CGRect, safe: UIEdgeInsets) -> UIEdgeInsets {
        var e = UIEdgeInsets.zero
        let open = b.inset(by: safe)
        for f in covers where f.intersects(open) {
            let top = f.maxY - b.minY
            let left = f.maxX - b.minX
            let bottom = b.maxY - f.minY
            let right = b.maxX - f.minX
            let costs: [CGFloat] = [top * b.width, left * b.height, bottom * b.width, right * b.height]
            guard let cheapest = costs.indices.min(by: { costs[$0] < costs[$1] }) else { continue }
            switch cheapest {
            case 0: e.top = max(e.top, top)
            case 1: e.left = max(e.left, left)
            case 2: e.bottom = max(e.bottom, bottom)
            default: e.right = max(e.right, right)
            }
        }
        for f in folds where f.intersects(b) {
            if f.height >= f.width {
                // Book pose: the fold runs from top to bottom.
                if f.minX - b.minX > b.maxX - f.maxX {
                    e.right = max(e.right, b.maxX - f.minX)
                } else {
                    e.left = max(e.left, f.maxX - b.minX)
                }
            } else {
                // Laptop pose: the fold runs across.
                if f.minY - b.minY >= b.maxY - f.maxY {
                    e.bottom = max(e.bottom, b.maxY - f.minY)
                } else {
                    e.top = max(e.top, f.maxY - b.minY)
                }
            }
        }
        return e
    }
}

/// Haptics for the page: window.webkit.messageHandlers.haptic.postMessage("selection").
/// The generators are kept and prepared ahead, so the tap is felt with the touch and not a beat later.
@MainActor
final class HapticBridge: NSObject, WKScriptMessageHandler {
    enum Feel: Equatable {
        case selection
        case impact(UIImpactFeedbackGenerator.FeedbackStyle, CGFloat)
        case notification(UINotificationFeedbackGenerator.FeedbackType)
        case prepare
        case none
    }

    /// The page's word for a moment, turned into what the hand feels. Pure, so it is checked without a device.
    nonisolated static func feel(for kind: String) -> Feel {
        switch kind {
        case "selection", "tab", "tick": return .selection
        case "light", "tap", "button": return .impact(.light, 0.8)
        case "swipe": return .impact(.medium, 0.6)
        case "like", "medium": return .impact(.medium, 0.8)
        case "soft": return .impact(.soft, 0.9)
        case "rigid": return .impact(.rigid, 0.7)
        case "success": return .notification(.success)
        case "warning": return .notification(.warning)
        case "error": return .notification(.error)
        case "prepare": return .prepare
        default: return .none
        }
    }

    /// Two taps closer than this are felt as one: a burst of messages never turns into a buzz.
    nonisolated static func tooSoon(last: TimeInterval, now: TimeInterval) -> Bool { now - last < 0.04 }

    private let selection = UISelectionFeedbackGenerator()
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let soft = UIImpactFeedbackGenerator(style: .soft)
    private let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private let notice = UINotificationFeedbackGenerator()
    private let breath = BreathHaptics()
    private var last: TimeInterval = 0

    override init() {
        super.init()
        selection.prepare()
        light.prepare()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true else { return }
        let kind = (message.body as? String) ?? ((message.body as? [String: Any])?["kind"] as? String) ?? ""
        play(kind)
    }

    func play(_ kind: String) {
        // The breathing exercise: "breath-in", "breath-out", "breath-stop".
        if kind.hasPrefix("breath") {
            breath.handle(kind)
            return
        }
        let feel = HapticBridge.feel(for: kind)
        if feel == .prepare {
            selection.prepare(); light.prepare(); medium.prepare()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard feel != .none, !HapticBridge.tooSoon(last: last, now: now) else { return }
        last = now
        switch feel {
        case .selection:
            selection.selectionChanged(); selection.prepare()
        case .impact(let style, let intensity):
            let generator = style == .medium ? medium : style == .soft ? soft : style == .rigid ? rigid : light
            generator.impactOccurred(intensity: intensity); generator.prepare()
        case .notification(let type):
            notice.notificationOccurred(type); notice.prepare()
        case .prepare, .none:
            break
        }
    }
}

/// The SOS breathing exercise: one soft, continuous vibration that swells while breathing in
/// and fades away while breathing out, like a hand on the chest. Core Haptics, iPhone 8 and later.
@MainActor
final class BreathHaptics {
    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?

    /// Intensity at the start and the end of a phase, and its length. Pure, so it is checked without a device.
    nonisolated static func ramp(inhale: Bool) -> (from: Float, to: Float, seconds: Double) {
        inhale ? (0.08, 0.6, 4) : (0.6, 0.03, 6)
    }

    func handle(_ kind: String) {
        switch kind {
        case "breath-in": play(inhale: true)
        case "breath-out": play(inhale: false)
        default: stop()
        }
    }

    private func play(inhale: Bool) {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            if engine == nil {
                let made = try CHHapticEngine()
                made.isAutoShutdownEnabled = true
                engine = made
            }
            try engine?.start()
            let ramp = BreathHaptics.ramp(inhale: inhale)
            let swell = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.12),
                ],
                relativeTime: 0,
                duration: ramp.seconds
            )
            let curve = CHHapticParameterCurve(
                parameterID: .hapticIntensityControl,
                controlPoints: [
                    CHHapticParameterCurve.ControlPoint(relativeTime: 0, value: ramp.from),
                    CHHapticParameterCurve.ControlPoint(relativeTime: ramp.seconds, value: ramp.to),
                ],
                relativeTime: 0
            )
            let pattern = try CHHapticPattern(events: [swell], parameterCurves: [curve])
            try? player?.stop(atTime: CHHapticTimeImmediate)
            player = try engine?.makeAdvancedPlayer(with: pattern)
            try player?.start(atTime: CHHapticTimeImmediate)
        } catch {
            // A stopped or reset engine is made again on the next phase.
            player = nil
            engine = nil
        }
    }

    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }
}

@MainActor
final class Host: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, UNUserNotificationCenterDelegate {
    weak var web: WKWebView?
    let haptics = HapticBridge()
    var listener: Task<Void, Never>?

    /// "1.0.0 (2)" for Settings; the page falls back to its own text when a part is missing.
    nonisolated static func versionLabel(short: String?, build: String?) -> String {
        let version = (short?.isEmpty == false ? short : nil) ?? "1.0.0"
        guard let build, !build.isEmpty else { return version }
        return version + " (" + build + ")"
    }
    // Three auto-renewing subscriptions in one group: <bundle id>.pro.week / .pro.month / .pro.year.
    static let plans = ["week", "month", "year"]
    private var productIDs: [String] { Host.plans.map { (Bundle.main.bundleIdentifier ?? "") + ".pro." + $0 } }
    private var products: [Product] = []
    private var busy = false
    private var english = true
    private func label(_ en: String, _ ru: String) -> String { english ? en : ru }

    var promotions: Task<Void, Never>?
    /// Purchases started on the App Store product page (promoted subscriptions) finish here.
    private func listenForPromotions() {
        promotions = Task { [weak self] in
            for await intent in PurchaseIntent.intents {
                guard !Task.isCancelled, let self else { return }
                await self.buyPromoted(intent.product)
            }
        }
    }
    private func buyPromoted(_ product: Product) async {
        guard productIDs.contains(product.id) else { return }
        if await entitlement() { await reply("", pro: true, code: "active"); return }
        busy = true
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(.verified(let tx)):
                await tx.finish()
                await reply(label("PRO is active.", "PRO активен."), pro: true, code: "active")
            case .success(.unverified(_, _)): await reply("", code: "unverified")
            case .pending: await reply("", code: "pending")
            default: await reply("", pro: true)
            }
        } catch {
            await reply("", code: "offline")
        }
    }
    func listen() {
        listenForPromotions()
        listener = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                guard !Task.isCancelled, let self else { return }
                if case .verified(let transaction) = result, self.productIDs.contains(transaction.productID) {
                    await transaction.finish()
                    await self.reply("", pro: true)
                }
            }
        }
    }
    /// Asks iOS once. A "Don't Allow" in the system prompt is respected: no jump to Settings.
    /// Only when notifications were already turned off in Settings (iOS will not ask again) does the switch open Settings;
    /// the choice is kept, so reminders start as soon as they are allowed there.
    static func askForNotifications(_ center: UNUserNotificationCenter, defaults: UserDefaults, key: String) async {
        if await center.notificationSettings().authorizationStatus == .denied {
            defaults.set(true, forKey: key)
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
        } else {
            let accepted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            defaults.set(accepted, forKey: key)
        }
    }

    /// "HH:MM" from the page or from storage; anything else gives 21:00.
    nonisolated static func reminderTime(_ text: String?) -> (hour: Int, minute: Int) {
        let parts = (text ?? "").split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return (21, 0) }
        return (parts[0], parts[1])
    }

    /// A system list sheet (language and similar choices): the page sends the items, gets back the chosen id, or "" when closed.
    private func presentChoice(_ p: [String: String]) {
        guard let web, let data = p["items"]?.data(using: .utf8),
              let items = try? JSONDecoder().decode([ChoiceItem].self, from: data), !items.isEmpty else { return }
        var top = web.window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let top else { return }
        weak var sheet: UIViewController?
        let list = ChoiceSheet(title: p["title"] ?? "", items: items, selected: p["selected"] ?? "", closeLabel: p["close"] ?? "Close") { [weak self] id in
            sheet?.dismiss(animated: true)
            Task { try? await self?.web?.callAsyncJavaScript("window.nativeChoice?.(id)", arguments: ["id": id ?? ""], in: nil, contentWorld: .page) }
        }
        let controller = UIHostingController(rootView: list.environment(\.locale, Locale(identifier: p["lang"] ?? "en")))
        controller.sheetPresentationController?.detents = [.medium(), .large()]
        controller.sheetPresentationController?.prefersGrabberVisible = true
        sheet = controller
        top.present(controller, animated: true)
    }

    /// The system share sheet for a short text (the game's round results).
    private func presentShare(_ text: String) {
        guard let web, !text.isEmpty else { return }
        var top = web.window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let top else { return }
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = web
            popover.sourceRect = CGRect(x: web.bounds.midX, y: web.bounds.maxY - 90, width: 1, height: 1)
        }
        top.present(controller, animated: true)
    }

    /// Face ID (or the passcode) before the journal opens. Without a passcode on the phone there is nothing to check, so it opens.
    private func unlock(reason: String) {
        Task {
            let context = LAContext()
            var problem: NSError?
            var ok = true
            if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) {
                ok = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason.isEmpty ? "Unlock" : reason)) ?? false
            }
            try? await web?.callAsyncJavaScript("window.nativeUnlock?.(ok)", arguments: ["ok": ok], in: nil, contentWorld: .page)
        }
    }

    private var reminderTask: Task<Void, Never>?
    private func updateReminders(_ p: [String:String]) {
        reminderTask?.cancel()
        reminderTask = Task {
            let center = UNUserNotificationCenter.current()
            let defaults = UserDefaults.standard
            let enabledKey = "party.reminders.enabled"
            let action = p["action"]
            if action == "enable-reminder" {
                await Host.askForNotifications(center, defaults: defaults, key: enabledKey)
            } else if action == "disable-reminder" { defaults.set(false, forKey: enabledKey) }
            let permission = await center.notificationSettings().authorizationStatus
            let enabled = defaults.bool(forKey: enabledKey) && [.authorized,.provisional,.ephemeral].contains(permission)
            guard !Task.isCancelled else { return }
            try? await web?.callAsyncJavaScript("window.reminderResult?.(enabled)", arguments:["enabled":enabled], in:nil, contentWorld:.page)
            let pending = await center.pendingNotificationRequests()
            guard !Task.isCancelled else { return }
            let old = pending.map(\.identifier).filter { $0.hasPrefix("party.week.") }
            guard enabled else { center.removePendingNotificationRequests(withIdentifiers:old); return }
            var cal = Calendar(identifier:.iso8601)
            cal.timeZone = .current
            let now = Date()
            guard let monday = cal.dateInterval(of:.weekOfYear, for:now)?.start else { return }
            let teasers = (try? JSONDecoder().decode([String].self, from:Data((p["teasers"] ?? "[]").utf8))) ?? []
            var planned = Set<String>()
            for offset in 0..<32 {
                guard !Task.isCancelled, let week = cal.date(byAdding:.weekOfYear,value:offset,to:monday) else { return }
                let number = cal.component(.weekOfYear,from:week)
                let key = "party.week.\(cal.component(.yearForWeekOfYear,from:week)).\(number)"
                let friday = cal.date(byAdding:.day,value:4,to:week)!
                let saturday = number % 2 == 0
                let day = saturday ? cal.date(byAdding:.day,value:1,to:friday)! : friday
                let date = cal.date(bySettingHour:saturday ? 20 : 19,minute:saturday ? 0 : 30,second:0,of:day)!
                // Once this week's slot has passed it is not planned again.
                // No PRO offers in reminders: App Review 4.5.4 allows promotions only with separate consent.
                if date <= now || (defaults.object(forKey:key) as? Date).map({$0 <= now}) == true { continue }
                let content = UNMutableNotificationContent()
                var route = "friends"
                if saturday && !teasers.isEmpty { content.title=p["prefix"] ?? ""; content.body=teasers[(number/2)%teasers.count] }
                else if number % 4 == 3, let favorites=p["favorites"], !favorites.isEmpty { route="favorites";content.title=favorites+" ❤️";content.body=p["warm"] ?? "" }
                else { content.title=p["warm"] ?? ""; content.body=p["friends"] ?? "" }
                content.userInfo=["deck":route]
                let components=cal.dateComponents([.year,.month,.day,.hour,.minute],from:date)
                do {
                    try await center.add(UNNotificationRequest(identifier:key,content:content,trigger:UNCalendarNotificationTrigger(dateMatching:components,repeats:false)))
                    planned.insert(key)
                    defaults.set(date,forKey:key)
                } catch { continue }
            }
            if !Task.isCancelled { center.removePendingNotificationRequests(withIdentifiers:old.filter{!planned.contains($0)}) }
        }
    }

    /// Cubey: one evening reminder a day at 21:00 local time for the next 14 days.
    /// Today's is skipped when the evening mood is already logged; every app launch plans the days again.
    private var dailyTask: Task<Void, Never>?
    private func updateDaily(_ p: [String:String]) {
        dailyTask?.cancel()
        dailyTask = Task {
            let center = UNUserNotificationCenter.current()
            let defaults = UserDefaults.standard
            let enabledKey = "cubey.daily.enabled"
            let time = Host.reminderTime(defaults.string(forKey: "cubey.daily.time"))
            if p["action"] == "enable-daily" {
                await Host.askForNotifications(center, defaults: defaults, key: enabledKey)
            } else if p["action"] == "disable-daily" { defaults.set(false, forKey: enabledKey) }
            let permission = await center.notificationSettings().authorizationStatus
            let enabled = defaults.bool(forKey: enabledKey) && [.authorized, .provisional, .ephemeral].contains(permission)
            guard !Task.isCancelled else { return }
            try? await web?.callAsyncJavaScript("window.dailyResult?.(enabled)", arguments: ["enabled": enabled], in: nil, contentWorld: .page)
            let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("cubey.daily.") }
            guard !Task.isCancelled else { return }
            center.removePendingNotificationRequests(withIdentifiers: old)
            guard enabled else { return }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = .current
            let now = Date()
            for offset in 0..<14 {
                guard !Task.isCancelled else { return }
                guard let day = cal.date(byAdding: .day, value: offset, to: now),
                      let date = cal.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: day) else { continue }
                if date <= now || (offset == 0 && p["done"] == "1") { continue }
                let content = UNMutableNotificationContent()
                content.title = p["title"] ?? ""
                content.body = p["body"] ?? ""
                content.sound = .default
                content.userInfo = ["deck": "checkin"]
                let parts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
                let id = "cubey.daily.\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
                try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
            }
        }
    }

    private var pendingDeck: String?
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        pendingDeck = response.notification.request.content.userInfo["deck"] as? String
        await openReminder()
    }
    private func openReminder() async {
        guard let deck=pendingDeck, let web else { return }
        let result = try? await web.callAsyncJavaScript("return window.openReminderDeck?.(deck) === true", arguments:["deck":deck], in:nil, contentWorld:.page)
        if result as? Bool == true { pendingDeck=nil }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await openReminder() }
        // By now the page shows its own launch tile on an opaque background; the native one underneath can go.
        Task { @MainActor [weak webView] in
            try? await Task.sleep(for: .seconds(2))
            (webView?.superview as? PageContainer)?.dropLaunchLogo()
        }
    }
    private func entitlement() async -> Bool {
        for await result in StoreKit.Transaction.currentEntitlements {
            if case .verified(let tx) = result, productIDs.contains(tx.productID), tx.revocationDate == nil { return true }
        }
        return false
    }
    /// What the page needs to draw the plans: price, period and the free days a new subscriber gets.
    private func planInfo() async -> [[String: Any]] {
        var list: [[String: Any]] = []
        for product in products {
            guard let plan = Host.plans.first(where: { product.id.hasSuffix(".pro." + $0) }) else { continue }
            var freeDays = 0
            let eligible = await product.subscription?.isEligibleForIntroOffer ?? false
            if eligible, let offer = product.subscription?.introductoryOffer, offer.paymentMode == .freeTrial {
                let unit = offer.period.unit
                freeDays = offer.period.value * (unit == .day ? 1 : unit == .week ? 7 : unit == .month ? 30 : unit == .year ? 365 : 0)
            }
            var info: [String: Any] = ["plan": plan, "price": product.displayPrice, "freeDays": freeDays]
            // The yearly plan also shows what it comes to per month, in the store's own currency format.
            if plan == "year" { info["perMonth"] = (product.price / 12).formatted(product.priceFormatStyle) }
            list.append(info)
        }
        return list
    }
    private func reply(_ message: String, pro: Bool = false, code: String = "") async {
        let owned = await entitlement()
        let plans = await planInfo()
        // Subscriptions only; the page's old 72-hour trial stays off (trialStart 0).
        let payload: [String: Any] = ["trialStart": 0, "owned": owned, "plans": plans, "message": message, "code": code, "pro": pro]
        try? await web?.callAsyncJavaScript("window.appNativeReply?.(payload)", arguments: ["payload": payload], in: nil, contentWorld: .page)
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true,
              let payload = message.body as? [String: String], let action = payload["action"] else { return }
        if ["sync-reminder","enable-reminder","disable-reminder"].contains(action) { updateReminders(payload);return }
        if ["sync-daily","enable-daily","disable-daily"].contains(action) { updateDaily(payload);return }
        if action == "haptic" { haptics.play(payload["kind"] ?? "light"); return }
        // The game screen holds still: only the card moves under the finger.
        if action == "scroll" { web?.scrollView.isScrollEnabled = payload["enabled"] != "0"; return }
        // Cubey's evening reminder at the time the person chose; the next plan of reminders uses it.
        if action == "remind-time" {
            let time = Host.reminderTime((payload["hour"] ?? "") + ":" + (payload["minute"] ?? ""))
            UserDefaults.standard.set(String(format: "%02d:%02d", time.hour, time.minute), forKey: "cubey.daily.time")
            return
        }
        if action == "choose" { presentChoice(payload); return }
        if action == "unlock" { unlock(reason: payload["reason"] ?? ""); return }
        if action == "share" { presentShare(payload["text"] ?? ""); return }
        english = payload["lang"] != "ru"
        Task {
            guard !busy else { await reply(label("Please wait for the current request.", "Дождись завершения запроса."), code: "wait"); return }
            busy = true
            defer { busy = false }
            do {
                switch action {
                case "status": await reply("")
                case "products", "buy":
                    if products.isEmpty { products = try await Product.products(for: productIDs) }
                    if products.isEmpty {
                        await reply(label("Subscriptions are not available in this storefront yet.", "Подписки пока недоступны в этом магазине."), pro: true, code: "unavailable"); return
                    }
                    if action == "products" { await reply("", pro: true); return }
                    guard let product = products.first(where: { $0.id.hasSuffix(".pro." + (payload["plan"] ?? "year")) }) else {
                        await reply(label("Subscriptions are not available in this storefront yet.", "Подписки пока недоступны в этом магазине."), pro: true, code: "unavailable"); return
                    }
                    if await entitlement() { await reply(label("PRO is active.", "PRO активен."), pro: true, code: "active"); return }
                    switch try await product.purchase() {
                    case .success(.verified(let tx)):
                        await tx.finish()
                        await reply(label("PRO is active.", "PRO активен."), pro: true, code: "active")
                    case .success(.unverified(_, _)): await reply(label("The purchase could not be verified.", "Не удалось подтвердить покупку."), code: "unverified")
                    case .pending: await reply(label("Awaiting approval.", "Покупка ожидает подтверждения."), code: "pending")
                    case .userCancelled: await reply("", pro: true)
                    @unknown default: await reply(label("Try again later.", "Попробуй позже."), code: "later")
                    }
                case "restore":
                    try await AppStore.sync()
                    let active = await entitlement()
                    await reply(active ? label("Restored.", "Подписка восстановлена.") : label("No active subscription found.", "Активная подписка не найдена."), pro: true, code: active ? "restored" : "none")
                case "manage":
                    if let scene = web?.window?.windowScene { try await AppStore.showManageSubscriptions(in: scene) }
                    await reply("", pro: true)
                case "update": await reply(try await checkVersion())
                default: await reply("")
                }
            } catch {
                await reply(label("Could not connect. Try again later.", "Не удалось подключиться. Попробуй позже."), code: "offline")
            }
        }
    }
    private struct Listing: Decodable {
        let version: String
        let trackId: Int
        let bundleId: String
    }
    private struct Response: Decodable { let results: [Listing] }
    private func checkVersion() async throws -> String {
        guard let id = Bundle.main.bundleIdentifier else { return label("App ID unavailable.", "ID приложения недоступен.") }
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        let region = Locale.current.region?.identifier ?? "US"
        components.queryItems = [URLQueryItem(name: "bundleId", value: id), URLQueryItem(name: "country", value: region)]
        let (data,response) = try await URLSession.shared.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard let listing = try JSONDecoder().decode(Response.self, from: data).results.first(where: { $0.bundleId == id }) else {
            return label("No public listing in this region yet.", "Публичной страницы в этом регионе пока нет.")
        }
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        if listing.version.compare(installed, options: .numeric) == .orderedDescending,
           let url = URL(string: "https://apps.apple.com/app/id" + String(listing.trackId)) {
            let opened = await UIApplication.shared.open(url)
            return opened ? label("Opened the App Store.", "Открыт App Store.") : label("Open the App Store to update.", "Открой App Store для обновления.")
        }
        return label("You have the latest public version.", "У тебя актуальная версия.")
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.isFileURL, url.lastPathComponent == "index.html" { decisionHandler(.allow); return }
        if action.navigationType == .linkActivated, url.scheme == "https" { UIApplication.shared.open(url) }
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" { UIApplication.shared.open(url) }
        return nil
    }
}

/// One row of a system choice list, sent by the page as JSON.
struct ChoiceItem: Identifiable, Decodable {
    let id: String
    let title: String
}

/// The iOS list sheet the pages use for language and similar choices: a checkmark on the current one, a close button.
struct ChoiceSheet: View {
    let title: String
    let items: [ChoiceItem]
    let selected: String
    let closeLabel: String
    let pick: @MainActor (String?) -> Void

    var body: some View {
        NavigationStack {
            List(items) { item in
                Button {
                    pick(item.id)
                } label: {
                    HStack {
                        Text(item.title).foregroundStyle(.primary)
                        Spacer()
                        if item.id == selected {
                            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { pick(nil) } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(Text(closeLabel))
                }
            }
        }
    }
}
