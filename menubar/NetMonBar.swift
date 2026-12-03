// NetMonBar (网络流量): menu bar front end for network_monitor (http://127.0.0.1:8787).
//
// Menu bar: an up/down traffic icon followed by today's total usage, e.g. "⇅ 1.2G".
// Click: a fixed-size native panel that mirrors the web dashboard's design
// (same palette, cards, panels, tables and charts) with its three tabs:
//   实时  rate cards, 5-minute chart, per-app live table with sparklines, proxies
//   历史  range / metric pickers, totals, stacked chart by app, legend, CSV export
//   排行  range / category / search, sortable per-app table, click for detail
//
// Build: menubar/build.sh  (produces menubar/build/网络流量.app)

import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

let BASE = "http://127.0.0.1:8787"
/// Tall enough to show the whole 实时 tab without scrolling; capped to the screen.
let PANEL_FULL_HEIGHT: CGFloat = 900
let PANEL: NSSize = {
    let visible = NSScreen.main?.visibleFrame.height ?? PANEL_FULL_HEIGHT + 40
    return NSSize(width: 640, height: min(PANEL_FULL_HEIGHT, visible - 40))
}()
let ROW_H: CGFloat = 36   // table row height including its 1 px divider

// MARK: - formatting

/// Headline numbers: no decimals below 1 GB, two decimals from 1 GB up.
/// short(): menu bar title ("74M", "1.23G"); big(): cards and header ("74 MB", "1.23 GB").
func short(_ n: Double) -> String {
    if n >= 1073741824 { return String(format: "%.2fG", n / 1073741824) }
    if n >= 1048576 { return String(format: "%.0fM", n / 1048576) }
    return String(format: "%.0fK", n / 1024)
}

func big(_ n: Double) -> String {
    if n >= 1073741824 { return String(format: "%.2f GB", n / 1073741824) }
    for (div, u) in [(1048576.0, "MB"), (1024.0, "KB")] where n >= div {
        return String(format: "%.0f %@", n / div, u)
    }
    return String(format: "%.0f B", n)
}

func bigRate(_ n: Double) -> String { big(n) + "/s" }

func bytes(_ n: Double) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var v = n, i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    if i == 0 { return String(format: "%.0f B", v) }
    return v >= 100 ? String(format: "%.0f %@", v, units[i]) : String(format: "%.1f %@", v, units[i])
}

func rate(_ n: Double) -> String { bytes(n) + "/s" }

func timeLabel(_ d: Date, _ bucket: String) -> String {
    let f = DateFormatter()
    switch bucket {
    case "1d": f.dateFormat = "M/d"
    case "1h": f.dateFormat = "M/d HH:00"
    case "1s", "10s": f.dateFormat = "HH:mm:ss"
    default: f.dateFormat = "HH:mm"
    }
    return f.string(from: d)
}

let CAT: [String: String] = ["app": "应用", "system": "系统服务", "cli": "命令行", "proxy": "代理", "other": "其他"]

// MARK: - theme (the web dashboard's tokens, light / dark)

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

func isDark(_ ap: NSAppearance) -> Bool { ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { isDark($0) ? NSColor(hex: dark) : NSColor(hex: light) })
}

enum T {
    static let page = dyn(0xf9f9f9, 0x0b0b0b)
    static let surface = dyn(0xffffff, 0x191919)
    static let surface2 = dyn(0xf3f3f3, 0x222222)
    static let text = dyn(0x191919, 0xefefef)
    static let text2 = dyn(0x666666, 0x9c9c9c)
    static let grid = dyn(0xe7e7e7, 0x303030)
    static let axis = dyn(0xc2c2c2, 0x474747)
    static let border = Color(nsColor: NSColor(name: nil) {
        isDark($0) ? NSColor(white: 1, alpha: 0.10) : NSColor(hex: 0x0b0b0b, alpha: 0.10) })
    static let live = Color(nsColor: NSColor(hex: 0x0aac23))
}

let SLOTS: [Color] = [
    dyn(0x257de0, 0x338ced), dyn(0xf47230, 0xe76624), dyn(0x00b894, 0x00a888), dyn(0xf2a600, 0xd28e05),
    dyn(0xee7fac, 0xe24d8b), dyn(0x008a17, 0x0aac23), dyn(0x6a4ce2, 0x9887ef), dyn(0xec4647, 0xeb6263),
]
let OTHER = dyn(0xb4b4b4, 0x5c5c5c)
let C_RX = SLOTS[0], C_TX = SLOTS[1]

// MARK: - API models

struct RX: Decodable { var rx: Double; var tx: Double }
struct Totals: Decodable { let rx: Double; let tx: Double; let prx: Double; let ptx: Double; let apps: Int; let proxy: RX }
struct Summary: Decodable { let today: Totals; let month: Totals }
struct AppRow: Decodable, Identifiable, Hashable {
    let id: Int; let name: String; let category: String; let rx: Double; let tx: Double
    var prx: Double? = 0; var ptx: Double? = 0; var path: String? = nil
    var total: Double { rx + tx }
    var proxied: Double { (prx ?? 0) + (ptx ?? 0) }
}
struct Live: Decodable { let ts: Int; let total: RX; let proxy: RX; let proxied: RX; let apps: [AppRow]; let proxy_ports: [Int]? }
struct Meta: Decodable { let id: Int; let name: String; let category: String }
struct RecentItem: Decodable { let ts: Int; let rx: Double; let tx: Double; let apps: [String: [Double]] }
struct Recent: Decodable { let items: [RecentItem]; let apps: [String: Meta?] }
struct Series: Decodable { let id: Int?; let name: String; let category: String; let rx: [Double]; let tx: [Double]; let prx: [Double]; let ptx: [Double] }
struct Pair: Decodable { let rx: [Double]; let tx: [Double] }
struct Usage: Decodable { let bucket: String; let ts: [Int]; let series: [Series]; let proxy: Pair? }
struct Top: Decodable { let apps: [AppRow] }
struct AppInfo: Decodable { let id: Int; let name: String; let category: String; let path: String?; let bundle_id: String?; let first_seen: Int?; let last_seen: Int? }

func get<T: Decodable>(_ path: String) async -> T? {
    guard let url = URL(string: BASE + path) else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = 5
    guard let (data, resp) = try? await URLSession.shared.data(for: req),
          (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
}

// MARK: - usage limits (强提醒)

let GB = 1073741824.0

enum Limits {
    static let d = UserDefaults.standard
    static func register() {
        d.register(defaults: ["dailyOn": true, "dailyGB": 1.0, "monthlyOn": false, "monthlyGB": 30.0])
    }
    static var dailyOn: Bool { d.bool(forKey: "dailyOn") }
    static var monthlyOn: Bool { d.bool(forKey: "monthlyOn") }
    static var daily: Double { max(0.01, d.double(forKey: "dailyGB")) * GB }
    static var monthly: Double { max(0.01, d.double(forKey: "monthlyGB")) * GB }
    static func key(_ fmt: String) -> String {
        let f = DateFormatter(); f.dateFormat = fmt; return f.string(from: Date())
    }
}

// MARK: - shared state

struct LivePoint: Identifiable { let ts: Int; let rx: Double; let tx: Double; var id: Int { ts } }

struct AppHist {
    var meta: Meta
    var spark: [Double] = []   // rx+tx per second, last 60 s
    var last = 0               // last second with traffic
    var cur: AppRow?           // this second's row, nil when idle
}

@MainActor
final class Store: ObservableObject {
    @Published var summary: Summary?
    @Published var live: Live?
    @Published var points: [LivePoint] = []
    @Published var hist: [Int: AppHist] = [:]
    @Published var online = true
    @Published var icons: [Int: NSImage] = [:]
    @Published var detail: AppRow?
    @Published var showSettings = false
    @Published var overDay = false
    @Published var overMonth = false
    var onTitle: ((String, String, Bool) -> Void)?
    var onAlert: ((String, String) -> Void)?

    private var liveTimer: Timer?
    private var iconLoading = Set<Int>()

    init() {
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshSummary() }
        }
        Task { await refreshSummary() }
    }

    func refreshSummary() async {
        guard let s: Summary = await get("/api/summary") else {
            online = false
            onTitle?(" –", "采集程序未运行", false)
            return
        }
        online = true
        summary = s
        let t = s.today
        checkLimits(s)
        var tip = "今日已用 \(big(t.rx + t.tx))（↓\(big(t.rx)) ↑\(big(t.tx))）"
        if Limits.dailyOn { tip += "，每日上限 \(big(Limits.daily))" }
        onTitle?(" " + short(t.rx + t.tx), tip, overDay || overMonth)
    }

    /// Raise the strong alert the first time today's / this month's total passes its limit.
    func checkLimits(_ s: Summary) {
        let day = s.today.rx + s.today.tx, month = s.month.rx + s.month.tx
        overDay = Limits.dailyOn && day >= Limits.daily
        overMonth = Limits.monthlyOn && month >= Limits.monthly
        let d = UserDefaults.standard
        if overDay, d.string(forKey: "alertedDay") != Limits.key("yyyy-MM-dd") {
            d.set(Limits.key("yyyy-MM-dd"), forKey: "alertedDay")
            alert(period: "今日", used: day, limit: Limits.daily, t: s.today, range: "today")
        } else if overMonth, d.string(forKey: "alertedMonth") != Limits.key("yyyy-MM") {
            d.set(Limits.key("yyyy-MM"), forKey: "alertedMonth")
            alert(period: "本月", used: month, limit: Limits.monthly, t: s.month, range: "month")
        }
    }

    func alert(period: String, used: Double, limit: Double, t: Totals, range: String) {
        Task {
            let top: Top? = await get("/api/top?range=\(range)")
            let apps = (top?.apps ?? []).filter { $0.category != "proxy" }.prefix(3)
                .map { "\($0.name) \(big($0.total))" }.joined(separator: "、")
            let title = "\(period)流量已超过 \(big(limit))"
            var body = "\(period)已用 \(big(used))（↓ 下载 \(big(t.rx)) · ↑ 上传 \(big(t.tx))）。"
            if !apps.isEmpty { body += "\n\n用得最多：\(apps)" }
            onAlert?(title, body)
        }
    }

    func testAlert() {
        guard let s = summary else { return }
        alert(period: "今日", used: s.today.rx + s.today.tx, limit: Limits.daily, t: s.today, range: "today")
    }

    func shown() {
        Task {
            let stale = points.last.map { Int(Date().timeIntervalSince1970) - $0.ts > 5 } ?? true
            if stale, let r: Recent = await get("/api/recent?seconds=300") { seed(r) }
            await refreshLive()
            await refreshSummary()
        }
        liveTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshLive() }
        }
        RunLoop.main.add(t, forMode: .common)
        liveTimer = t
    }

    func hidden() { liveTimer?.invalidate(); liveTimer = nil }

    private func seed(_ r: Recent) {
        points = r.items.map { LivePoint(ts: $0.ts, rx: $0.rx, tx: $0.tx) }
        var h: [Int: AppHist] = [:]
        let tail = r.items.suffix(60)
        for (k, m) in r.apps {
            guard let m, let id = Int(k), m.category != "proxy" else { continue }
            var e = AppHist(meta: m)
            for it in tail {
                let v = it.apps[k] ?? [0, 0]
                let s = (v.first ?? 0) + (v.count > 1 ? v[1] : 0)
                e.spark.append(s)
                if s > 0 { e.last = it.ts }
            }
            h[id] = e
        }
        hist = h
    }

    func refreshLive() async {
        guard let l: Live = await get("/api/live.json") else { online = false; return }
        online = true
        if let prev = live, prev.ts >= l.ts { return }
        live = l
        points.append(LivePoint(ts: l.ts, rx: l.total.rx, tx: l.total.tx))
        if points.count > 300 { points.removeFirst(points.count - 300) }
        var h = hist
        var seen = Set<Int>()
        for a in l.apps where a.category != "proxy" {
            seen.insert(a.id)
            var e = h[a.id] ?? AppHist(meta: Meta(id: a.id, name: a.name, category: a.category))
            e.meta = Meta(id: a.id, name: a.name, category: a.category)
            e.spark.append(a.total)
            if a.total > 0 { e.last = l.ts }
            e.cur = a
            h[a.id] = e
        }
        for (id, var e) in h where !seen.contains(id) {
            e.spark.append(0); e.cur = nil; h[id] = e
        }
        for (id, var e) in h where e.spark.count > 60 {
            e.spark.removeFirst(e.spark.count - 60); h[id] = e
        }
        h = h.filter { l.ts - $0.value.last < 600 || $0.value.cur != nil }
        hist = h
    }

    func icon(_ id: Int) -> NSImage? {
        if let i = icons[id] { return i }
        if !iconLoading.contains(id) {
            iconLoading.insert(id)
            Task {
                guard let url = URL(string: "\(BASE)/api/icon?id=\(id)"),
                      let (d, r) = try? await URLSession.shared.data(from: url),
                      (r as? HTTPURLResponse)?.statusCode == 200, let img = NSImage(data: d) else { return }
                icons[id] = img
            }
        }
        return nil
    }
}

// MARK: - building blocks (web dashboard components)

struct AppIcon: View {
    @EnvironmentObject var store: Store
    let id: Int; let name: String; var size: CGFloat = 22
    var body: some View {
        Group {
            if let img = store.icon(id) {
                Image(nsImage: img).resizable().interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: size * 0.23).fill(OTHER)
                    .overlay(Text(String(name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.5, weight: .semibold)).foregroundColor(.white))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
    }
}

struct Tag: View {
    let category: String
    var body: some View {
        Text(CAT[category] ?? category).font(.system(size: 11)).foregroundStyle(T.text2)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(T.surface2))
            .fixedSize()
    }
}

struct Swatch: View {
    let color: Color
    var body: some View { RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 10, height: 10) }
}

struct Card: View {
    let k: String; let v: String; var sub: String = ""; var large = false
    var limit: Double? = nil; var used: Double = 0   // optional usage limit bar
    var onSetLimit: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: large ? 4 : 2) {
            HStack {
                Text(k).font(.system(size: 12)).foregroundStyle(T.text2)
                Spacer()
                if let limit {
                    Button { onSetLimit?() } label: {
                        Text("上限 \(big(limit)) · \(Int(used / limit * 100))%").font(.system(size: 11))
                            .foregroundStyle(used >= limit ? SLOTS[7] : T.text2)
                    }.buttonStyle(.plain)
                } else if let onSetLimit {
                    Button("设置上限") { onSetLimit() }.buttonStyle(.plain)
                        .font(.system(size: 11)).foregroundStyle(C_RX)
                }
            }
            Text(v).font(.system(size: large ? 28 : 20, weight: .semibold)).monospacedDigit()
                .foregroundStyle(limit.map { used >= $0 } == true ? SLOTS[7] : T.text)
                .lineLimit(1).minimumScaleFactor(0.6)
            if limit == nil && onSetLimit != nil {
                Spacer().frame(height: 9)   // same height as the limit bar, so both cards line up
            }
            if let limit {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(T.surface2)
                        Capsule().fill(used >= limit ? SLOTS[7] : C_RX)
                            .frame(width: g.size.width * min(1, used / limit))
                    }
                }.frame(height: 5).padding(.vertical, 2)
            }
            if !sub.isEmpty {
                Text(sub).font(.system(size: 11)).foregroundStyle(T.text2).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(T.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(T.border))
    }
}

struct PanelBox<Content: View, Trailing: View>: View {
    var title: String = ""
    var note: String = ""
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                HStack(spacing: 10) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(T.text)
                    if !note.isEmpty { Text(note).font(.system(size: 11)).foregroundStyle(T.text2).lineLimit(1) }
                    Spacer(minLength: 0)
                    trailing()
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(T.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(T.border))
    }
}

extension PanelBox where Trailing == EmptyView {
    init(title: String = "", note: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.note = note; self.trailing = { EmptyView() }; self.content = content
    }
}

/// `.seg` in the web page: a pill group with the selected button raised.
struct Seg: View {
    let options: [(String, String)]
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { tag, label in
                let on = tag == selection
                Button { selection = tag } label: {
                    Text(label).font(.system(size: 12, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? T.text : T.text2)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? T.surface2 : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(T.page))
        .fixedSize()
    }
}

/// `.btn` in the web page.
struct WebButton: View {
    let title: String; let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12)).foregroundStyle(T.text)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(T.surface))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(T.border))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct HLine: View {
    var body: some View { Rectangle().fill(T.grid).frame(height: 1) }
}

struct Sparkline: View {
    let values: [Double]; let color: Color
    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1 else { return }
            let mx = max(1, values.max() ?? 1)
            var p = Path()
            for (i, v) in values.enumerated() {
                let pt = CGPoint(x: 1 + CGFloat(i) / CGFloat(values.count - 1) * (size.width - 2),
                                 y: size.height - 1 - CGFloat(v / mx) * (size.height - 3))
                i == 0 ? p.move(to: pt) : p.addLine(to: pt)
            }
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        .frame(width: 96, height: 22)
    }
}

struct LegendRow: View {
    let items: [(String, Color)]
    var body: some View {
        HStack(spacing: 14) {
            ForEach(items, id: \.0) { n, c in
                HStack(spacing: 6) { Swatch(color: c); Text(n) }
            }
        }
        .font(.system(size: 12)).foregroundStyle(T.text2)
    }
}

struct Tooltip: View {
    let title: String
    let rows: [(String, Color, String)]
    var total: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 11)).foregroundStyle(T.text2).padding(.bottom, 1)
            ForEach(rows.indices, id: \.self) { i in
                HStack(spacing: 6) {
                    Swatch(color: rows[i].1)
                    Text(rows[i].0).lineLimit(1)
                    Spacer(minLength: 12)
                    Text(rows[i].2).fontWeight(.medium).monospacedDigit()
                }
            }
            if let total {
                HLine().padding(.vertical, 2)
                HStack { Text("合计"); Spacer(); Text(total).fontWeight(.medium).monospacedDigit() }
            }
        }
        .font(.system(size: 12)).foregroundStyle(T.text)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(width: 210)
        .background(RoundedRectangle(cornerRadius: 8).fill(T.surface).shadow(color: .black.opacity(0.12), radius: 8, y: 4))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(T.border))
    }
}

func yAxis(_ fmt: @escaping (Double) -> String) -> some AxisContent {
    AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { v in
        AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(T.grid)
        AxisValueLabel {
            if let d = v.as(Double.self) { Text(fmt(d)).font(.system(size: 11)).foregroundStyle(T.text2) }
        }
    }
}

/// Tick labels: dates for day buckets, clock times when the range is within ~a day.
func xAxis(_ bucket: String, span: TimeInterval = 0) -> some AxisContent {
    let fmt = bucket == "1d" ? "1d" : bucket == "1s" ? "1s" : span < 30 * 3600 ? "1m" : "1h"
    return AxisMarks(values: .automatic(desiredCount: 5)) { v in
        AxisValueLabel(collisionResolution: .greedy) {
            if let d = v.as(Date.self) { Text(timeLabel(d, fmt)).font(.system(size: 11)).foregroundStyle(T.text2) }
        }
    }
}

func spanOf(_ u: Usage) -> TimeInterval {
    let d = xDomain(u)
    return d.upperBound.timeIntervalSince(d.lowerBound)
}

/// Full time range of a usage response, so charts don't zoom in to the buckets that have data.
func xDomain(_ u: Usage) -> ClosedRange<Date> {
    let step: TimeInterval = u.bucket == "1d" ? 86400 : u.bucket == "1h" ? 3600 : u.bucket == "1m" ? 60 : 10
    let a = Date(timeIntervalSince1970: TimeInterval(u.ts.first ?? 0))
    let b = Date(timeIntervalSince1970: TimeInterval(u.ts.last ?? 0) + step)
    return a...max(b, a.addingTimeInterval(step))
}

func unitOf(_ bucket: String) -> Calendar.Component {
    bucket == "1d" ? .day : bucket == "1h" ? .hour : bucket == "1m" ? .minute : .second
}

/// Index of the bucket the pointer is in (bars are drawn from the bucket start).
func bucketIndex(_ ts: [Int], _ d: Date) -> Int? {
    let t = d.timeIntervalSince1970
    return ts.lastIndex(where: { Double($0) <= t }) ?? (ts.isEmpty ? nil : 0)
}

// MARK: - 实时

struct LiveTab: View {
    @EnvironmentObject var store: Store
    @AppStorage("showIdle") private var showIdle = false
    @AppStorage("dailyOn") private var dailyOn = true
    @AppStorage("dailyGB") private var dailyGB = 1.0
    @AppStorage("monthlyOn") private var monthlyOn = false
    @AppStorage("monthlyGB") private var monthlyGB = 30.0

    var body: some View {
        VStack(spacing: 12) {
            cards
            PanelBox(title: "整机速率", note: "最近 5 分钟，不含代理进程自身的转发流量") {
                LiveChart().frame(height: 170)
                LegendRow(items: [("下载", C_RX), ("上传", C_TX)])
            }
            PanelBox(title: "各应用实时速率", trailing: {
                Toggle("显示最近 5 分钟内空闲的应用", isOn: $showIdle)
                    .toggleStyle(.checkbox).font(.system(size: 12)).foregroundStyle(T.text2)
            }) { appTable }
            proxies
        }
    }

    var cards: some View {
        let s = store.summary
        let detail = { (t: Totals) in "↓ 下载 \(big(t.rx))  ·  ↑ 上传 \(big(t.tx))  ·  经代理 \(big(t.prx + t.ptx))" }
        return HStack(alignment: .top, spacing: 12) {
            Card(k: "今日总量", v: s.map { big($0.today.rx + $0.today.tx) } ?? "–",
                 sub: s.map { detail($0.today) } ?? " ", large: true,
                 limit: dailyOn ? dailyGB * GB : nil, used: s.map { $0.today.rx + $0.today.tx } ?? 0,
                 onSetLimit: { store.showSettings = true })
            Card(k: "本月总量", v: s.map { big($0.month.rx + $0.month.tx) } ?? "–",
                 sub: s.map { detail($0.month) } ?? " ", large: true,
                 limit: monthlyOn ? monthlyGB * GB : nil, used: s.map { $0.month.rx + $0.month.tx } ?? 0,
                 onSetLimit: { store.showSettings = true })
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    var rows: [(Int, AppHist)] {
        let now = store.live?.ts ?? 0
        return store.hist
            .filter { $0.value.cur.map { $0.total > 0 } ?? false || (showIdle && now - $0.value.last < 300) }
            .sorted { a, b in
                let x = a.value.cur?.total ?? 0, y = b.value.cur?.total ?? 0
                return x != y ? x > y : a.value.last > b.value.last
            }
            .prefix(60).map { ($0.key, $0.value) }
    }

    var appTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("应用").frame(maxWidth: .infinity, alignment: .leading)
                Text("下载").frame(width: 76, alignment: .trailing)
                Text("上传").frame(width: 76, alignment: .trailing)
                Text("经代理").frame(width: 44, alignment: .trailing)
                Text("最近 60 秒").frame(width: 96, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(T.text2)
            .padding(.vertical, 6)
            HLine()
            let list = rows
            // fixed height: 5 rows visible, the rest scrolls inside
            ScrollView {
                VStack(spacing: 0) {
                    if list.isEmpty {
                        Text("当前没有应用在传输数据").font(.system(size: 13)).foregroundStyle(T.text2)
                            .frame(maxWidth: .infinity).frame(height: ROW_H * 5)
                    }
                    ForEach(list, id: \.0) { id, h in
                        Button { store.detail = h.cur ?? AppRow(id: id, name: h.meta.name, category: h.meta.category, rx: 0, tx: 0) } label: {
                            LiveRow(id: id, h: h)
                        }.buttonStyle(.plain)
                        HLine()
                    }
                }
            }
            .scrollIndicators(.automatic)
            .frame(height: ROW_H * 5)
        }
    }

    var proxies: some View {
        let l = store.live
        let ps = (l?.apps ?? []).filter { $0.category == "proxy" }
        let ports = (l?.proxy_ports ?? []).map(String.init).joined(separator: ", ")
        return PanelBox(title: "代理 / 隧道进程", note: "转发的是其他应用的流量，单独列出，不计入合计") {
            VStack(spacing: 0) {
                // fixed height: 2 rows visible, the rest scrolls inside
                ScrollView {
                    VStack(spacing: 0) {
                        if ps.isEmpty {
                            Text("代理进程当前没有流量。").font(.system(size: 12)).foregroundStyle(T.text2)
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: ROW_H)
                        }
                        ForEach(ps) { a in
                            HStack(spacing: 10) {
                                AppIcon(id: a.id, name: a.name)
                                Text(a.name).font(.system(size: 13)).foregroundStyle(T.text)
                                Spacer()
                                Text("↓ \(rate(a.rx))").frame(width: 100, alignment: .trailing)
                                Text("↑ \(rate(a.tx))").frame(width: 100, alignment: .trailing)
                            }
                            .font(.system(size: 13)).monospacedDigit().frame(height: ROW_H - 1)
                            HLine()
                        }
                    }
                }
                .frame(height: ROW_H * 2)
                Text("监听端口：\(ports.isEmpty ? "无" : ports)。").font(.system(size: 12)).foregroundStyle(T.text2)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
    }
}

struct LiveRow: View {
    let id: Int; let h: AppHist
    var body: some View {
        let c = h.cur
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                AppIcon(id: id, name: h.meta.name)
                Text(h.meta.name).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                Tag(category: h.meta.category)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text((c?.rx ?? 0) > 0 ? rate(c!.rx) : "–").frame(width: 76, alignment: .trailing)
            Text((c?.tx ?? 0) > 0 ? rate(c!.tx) : "–").frame(width: 76, alignment: .trailing)
            Text(c.map { $0.proxied > 0 ? "\(Int(($0.proxied / max(1, $0.total)) * 100))%" : "–" } ?? "–")
                .foregroundStyle(T.text2).frame(width: 44, alignment: .trailing)
            Sparkline(values: h.spark, color: C_RX).frame(width: 96, alignment: .leading)
        }
        .font(.system(size: 13)).monospacedDigit().foregroundStyle(T.text)
        .frame(height: ROW_H - 1).contentShape(Rectangle())
    }
}

struct LiveChart: View {
    @EnvironmentObject var store: Store
    @State private var hover: Date?
    var body: some View {
        let pts = store.points
        Chart {
            ForEach(pts) { p in
                LineMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(p.ts))), y: .value("v", p.rx),
                         series: .value("s", "下载")).foregroundStyle(C_RX)
                LineMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(p.ts))), y: .value("v", p.tx),
                         series: .value("s", "上传")).foregroundStyle(C_TX)
            }
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            if let h = hover, let p = pts.last(where: { Double($0.ts) <= h.timeIntervalSince1970 }) ?? pts.first {
                RuleMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(p.ts))))
                    .foregroundStyle(T.axis).lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .trailing, alignment: .top, spacing: 12,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        Tooltip(title: timeLabel(Date(timeIntervalSince1970: TimeInterval(p.ts)), "1s"),
                                rows: [("下载", C_RX, rate(p.rx)), ("上传", C_TX, rate(p.tx))])
                    }
            }
        }
        .chartYAxis { yAxis(rate) }
        .chartXAxis { xAxis("1s") }
        .chartXSelection(value: $hover)
    }
}

// MARK: - 历史

let RANGES: [(String, String)] = [("3h", "3 小时"), ("today", "今天"), ("24h", "24 小时"), ("7d", "7 天"),
                                  ("30d", "30 天"), ("month", "本月"), ("lastmonth", "上月"), ("365d", "12 个月")]
/// Bucket per range: about 24-365 bars, enough detail without thousands of marks.
let BUCKET: [String: String] = ["3h": "1m", "today": "1h", "24h": "1h", "7d": "1h", "30d": "1d",
                                "month": "1d", "lastmonth": "1d", "365d": "1d"]

struct HistTab: View {
    @EnvironmentObject var store: Store
    @AppStorage("histRange") private var range = "today"
    @AppStorage("histMetric") private var metric = "both"
    @State private var usage: Usage?
    @State private var hidden = Set<String>()
    @State private var tick = 0

    var body: some View {
        PanelBox {
            VStack(alignment: .leading, spacing: 10) {
                Seg(options: RANGES, selection: $range)
                HStack {
                    Seg(options: [("both", "合计"), ("rx", "下载"), ("tx", "上传")], selection: $metric)
                    Spacer()
                    WebButton(title: "导出 CSV") { exportCSV(range) }
                }
            }
            HistCards(usage: usage)
            HistChart(usage: usage, metric: metric, hidden: hidden).frame(height: 250)
            legend
            Text("\(stepText)一根柱子；前 8 个应用单独着色，其余合并为“其他”。点击图例可隐藏或显示某个应用。")
                .font(.system(size: 12)).foregroundStyle(T.text2)
        }
        .task(id: "\(range)|\(tick)") {
            usage = await get("/api/usage?range=\(range)&bucket=\(BUCKET[range] ?? "1h")&top=8")
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            if ["3h", "today", "24h"].contains(range) { tick += 1 }
        }
    }

    var stepText: String {
        ["10s": "每 10 秒", "1m": "每分钟", "1h": "每小时", "1d": "每天"][usage?.bucket ?? "1h"] ?? "每小时"
    }

    var legend: some View {
        let ss = usage?.series ?? []
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(Array(ss.enumerated()), id: \.offset) { i, s in
                Button {
                    if hidden.contains(s.name) { hidden.remove(s.name) } else { hidden.insert(s.name) }
                } label: {
                    HStack(spacing: 6) {
                        Swatch(color: s.id == nil ? OTHER : SLOTS[i % SLOTS.count])
                        Text("\(s.name) · \(bytes(pick(s, metric).reduce(0, +)))").lineLimit(1)
                    }
                    .font(.system(size: 12)).foregroundStyle(T.text2)
                    .opacity(hidden.contains(s.name) ? 0.35 : 1).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

func pick(_ s: Series, _ metric: String) -> [Double] {
    metric == "rx" ? s.rx : metric == "tx" ? s.tx : zip(s.rx, s.tx).map { $0 + $1 }
}

struct HistCards: View {
    let usage: Usage?
    var body: some View {
        let ss = usage?.series ?? []
        let rx = ss.reduce(0) { $0 + $1.rx.reduce(0, +) }
        let tx = ss.reduce(0) { $0 + $1.tx.reduce(0, +) }
        let p = ss.reduce(0) { $0 + $1.prx.reduce(0, +) + $1.ptx.reduce(0, +) }
        let px = (usage?.proxy?.rx.reduce(0, +) ?? 0) + (usage?.proxy?.tx.reduce(0, +) ?? 0)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
            Card(k: "下载", v: bytes(rx), sub: " ")
            Card(k: "上传", v: bytes(tx), sub: " ")
            Card(k: "经代理", v: bytes(p), sub: rx + tx > 0 ? "\(Int(p / (rx + tx) * 100))% 的流量" : " ")
            Card(k: "代理进程出口", v: bytes(px), sub: "不计入合计")
        }
    }
}

struct HistChart: View {
    let usage: Usage?; let metric: String; let hidden: Set<String>
    @State private var hover: Date?
    struct Bar: Identifiable { let id: String; let date: Date; let name: String; let value: Double }

    var body: some View {
        if let u = usage {
            let names = u.series.map(\.name)
            let colors = u.series.enumerated().map { i, s in s.id == nil ? OTHER : SLOTS[i % SLOTS.count] }
            let series = u.series.filter { !hidden.contains($0.name) }
            let bars = makeBars(u, series)
            if bars.isEmpty {
                Text("这个时间范围内还没有数据").font(.system(size: 13)).foregroundStyle(T.text2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart {
                    ForEach(bars) { b in
                        BarMark(x: .value("时间", b.date, unit: unitOf(u.bucket)), y: .value("流量", b.value))
                            .foregroundStyle(by: .value("应用", b.name))
                            .cornerRadius(2)
                    }
                    if let h = hover, let i = bucketIndex(u.ts, h) {
                        RuleMark(x: .value("时间", Date(timeIntervalSince1970: TimeInterval(u.ts[i])), unit: unitOf(u.bucket)))
                            .foregroundStyle(T.axis.opacity(0.35))
                            .annotation(position: .trailing, alignment: .top, spacing: 8,
                                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                tip(u, i, series, names, colors)
                            }
                    }
                }
                .chartForegroundStyleScale(domain: names, range: colors)
                .chartLegend(.hidden)
                .chartYAxis { yAxis { bytes($0) } }
                .chartXScale(domain: xDomain(u))
                .chartXAxis { xAxis(u.bucket, span: spanOf(u)) }
                .chartXSelection(value: $hover)
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func makeBars(_ u: Usage, _ series: [Series]) -> [Bar] {
        var out: [Bar] = []
        for s in series {
            for (i, v) in pick(s, metric).enumerated() where v > 0 {
                out.append(Bar(id: "\(s.name)|\(i)", date: Date(timeIntervalSince1970: TimeInterval(u.ts[i])), name: s.name, value: v))
            }
        }
        return out
    }

    func tip(_ u: Usage, _ i: Int, _ series: [Series], _ names: [String], _ colors: [Color]) -> some View {
        let rows = series.map { s in (s.name, colors[names.firstIndex(of: s.name) ?? 0], pick(s, metric)[i]) }
            .filter { $0.2 > 0 }.sorted { $0.2 > $1.2 }
        let total = rows.reduce(0) { $0 + $1.2 }
        return Tooltip(title: timeLabel(Date(timeIntervalSince1970: TimeInterval(u.ts[i])), u.bucket),
                       rows: rows.prefix(10).map { ($0.0, $0.1, bytes($0.2)) }, total: bytes(total))
    }
}

@MainActor func exportCSV(_ range: String) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.nameFieldStringValue = "traffic_\(range).csv"
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK, let dest = panel.url,
          let url = URL(string: "\(BASE)/api/export.csv?range=\(range)") else { return }
    Task { if let (d, _) = try? await URLSession.shared.data(from: url) { try? d.write(to: dest) } }
}

// MARK: - 排行

let RANK_RANGES: [(String, String)] = [("today", "今天"), ("yesterday", "昨天"), ("7d", "7 天"), ("30d", "30 天"),
                                       ("month", "本月"), ("lastmonth", "上月"), ("365d", "12 个月")]
let CATS: [(String, String)] = [("all", "全部"), ("app", "应用"), ("system", "系统服务"), ("cli", "命令行"), ("proxy", "代理")]

struct RankTab: View {
    @EnvironmentObject var store: Store
    @AppStorage("rankRange") private var range = "today"
    @AppStorage("rankCat") private var cat = "all"
    @AppStorage("rankSort") private var sortKey = "total"
    @State private var query = ""
    @State private var top: Top?
    @State private var tick = 0

    func key(_ a: AppRow) -> Double {
        switch sortKey {
        case "rx": return a.rx
        case "tx": return a.tx
        case "prx": return a.proxied
        default: return a.total
        }
    }

    var apps: [AppRow] {
        (top?.apps ?? [])
            .filter { cat == "all" ? $0.category != "proxy" : $0.category == cat }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || ($0.path ?? "").localizedCaseInsensitiveContains(query) }
            .sorted { key($0) > key($1) }
    }

    var body: some View {
        PanelBox {
            VStack(alignment: .leading, spacing: 10) {
                Seg(options: RANK_RANGES, selection: $range)
                HStack {
                    Seg(options: CATS, selection: $cat)
                    Spacer()
                    TextField("搜索应用", text: $query)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(T.border))
                        .frame(width: 150)
                }
            }
            table
        }
        .task(id: "\(range)|\(tick)") { top = await get("/api/top?range=\(range)") }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            if range == "today" { tick += 1 }
        }
    }

    func sortHeader(_ title: String, _ k: String, _ w: CGFloat) -> some View {
        Button { sortKey = k } label: {
            Text(title + (sortKey == k ? " ▾" : "")).frame(width: w, alignment: .trailing).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    var table: some View {
        let list = apps
        let sum = max(1, list.reduce(0) { $0 + $1.total })
        let mx = max(1, list.map(\.total).max() ?? 1)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("#").frame(width: 20, alignment: .leading)
                Text("应用").frame(maxWidth: .infinity, alignment: .leading)
                sortHeader("下载", "rx", 60)
                sortHeader("上传", "tx", 60)
                sortHeader("合计", "total", 64)
                sortHeader("经代理", "prx", 54)
                Text("占比").frame(width: 92, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(T.text2)
            .padding(.vertical, 6)
            HLine()
            if top != nil && list.isEmpty {
                Text("没有数据").font(.system(size: 13)).foregroundStyle(T.text2).padding(.vertical, 26)
            }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, a in
                Button { store.detail = a } label: {
                    RankRow(n: i + 1, a: a, share: a.total / sum, scale: mx, showTag: cat == "all")
                }.buttonStyle(.plain)
                HLine()
            }
        }
    }
}

struct RankRow: View {
    let n: Int; let a: AppRow; let share: Double; let scale: Double; var showTag = true
    var body: some View {
        HStack(spacing: 6) {
            Text("\(n)").foregroundStyle(T.text2).frame(width: 20, alignment: .leading)
            HStack(spacing: 8) {
                AppIcon(id: a.id, name: a.name)
                Text(a.name).lineLimit(1).truncationMode(.tail).help(a.path ?? "").layoutPriority(1)
                if showTag { Tag(category: a.category) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(bytes(a.rx)).frame(width: 60, alignment: .trailing)
            Text(bytes(a.tx)).frame(width: 60, alignment: .trailing)
            Text(bytes(a.total)).fontWeight(.semibold).frame(width: 64, alignment: .trailing)
            Text(a.proxied > 0 ? bytes(a.proxied) : "–").foregroundStyle(T.text2).frame(width: 54, alignment: .trailing)
            HStack(spacing: 6) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(T.surface2)
                        HStack(spacing: 2) {
                            Rectangle().fill(C_RX).frame(width: max(0, (g.size.width - 2) * a.rx / scale))
                            Rectangle().fill(C_TX).frame(width: max(0, (g.size.width - 2) * a.tx / scale))
                        }.clipShape(Capsule())
                    }
                }.frame(width: 46, height: 8)
                Text(String(format: "%.1f%%", share * 100)).font(.system(size: 11)).foregroundStyle(T.text2)
                    .frame(width: 40, alignment: .leading)
            }.frame(width: 92, alignment: .leading)
        }
        .font(.system(size: 12)).monospacedDigit().foregroundStyle(T.text)
        .padding(.vertical, 6).contentShape(Rectangle())
    }
}

// MARK: - App detail (the web page's dialog)

struct DetailDialog: View {
    @EnvironmentObject var store: Store
    let app: AppRow
    @State private var info: AppInfo?
    @State private var hour: Usage?
    @State private var day: Usage?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AppIcon(id: app.id, name: app.name, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(T.text).lineLimit(1)
                    Text(CAT[app.category] ?? "").font(.system(size: 12)).foregroundStyle(T.text2)
                }
                Spacer()
                WebButton(title: "关闭") { store.detail = nil }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            HLine()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    kv
                    HStack(spacing: 8) {
                        Text("最近 48 小时").font(.system(size: 14, weight: .semibold))
                        Text("每小时").font(.system(size: 11)).foregroundStyle(T.text2)
                    }
                    DualBars(usage: hour).frame(height: 160)
                    HStack(spacing: 8) {
                        Text("最近 30 天").font(.system(size: 14, weight: .semibold))
                        Text("每天").font(.system(size: 11)).foregroundStyle(T.text2)
                    }.padding(.top, 6)
                    DualBars(usage: day).frame(height: 160)
                    LegendRow(items: [("下载", C_RX), ("上传", C_TX)])
                }
                .foregroundStyle(T.text)
                .padding(.horizontal, 18).padding(.vertical, 16)
            }
        }
        .frame(width: PANEL.width - 40, height: PANEL.height - 90)
        .background(RoundedRectangle(cornerRadius: 12).fill(T.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(T.border))
        .task(id: app.id) {
            async let a: [AppInfo]? = get("/api/apps")
            async let h: Usage? = get("/api/usage?range=48h&bucket=1h&app=\(app.id)")
            async let d: Usage? = get("/api/usage?range=30d&bucket=1d&app=\(app.id)")
            info = await a?.first { $0.id == app.id }
            hour = await h
            day = await d
        }
    }

    var kv: some View {
        let s = day?.series.first
        let sum = { (x: [Double]?) in x?.reduce(0, +) ?? 0 }
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow { Text("路径").foregroundStyle(T.text2); Text(info?.path ?? "–").textSelection(.enabled) }
            if let b = info?.bundle_id, !b.isEmpty {
                GridRow { Text("Bundle ID").foregroundStyle(T.text2); Text(b).textSelection(.enabled) }
            }
            GridRow { Text("首次记录").foregroundStyle(T.text2); Text(fmt(info?.first_seen)) }
            GridRow { Text("最近活动").foregroundStyle(T.text2); Text(fmt(info?.last_seen)) }
            GridRow {
                Text("30 天合计").foregroundStyle(T.text2)
                Text("下载 \(bytes(sum(s?.rx))) · 上传 \(bytes(sum(s?.tx))) · 经代理 \(bytes(sum(s?.prx) + sum(s?.ptx)))")
            }
        }
        .font(.system(size: 12))
    }

    func fmt(_ t: Int?) -> String {
        guard let t else { return "–" }
        let f = DateFormatter(); f.dateFormat = "yyyy/M/d HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
    }
}

struct DualBars: View {
    let usage: Usage?
    @State private var hover: Date?
    struct B: Identifiable { let id: String; let d: Date; let k: String; let v: Double }

    var body: some View {
        if let u = usage {
            let s = u.series.first
            let bars = make(u, s)
            if bars.isEmpty {
                Text("没有数据").font(.system(size: 13)).foregroundStyle(T.text2).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart {
                    ForEach(bars) { b in
                        BarMark(x: .value("t", b.d, unit: unitOf(u.bucket)), y: .value("v", b.v))
                            .foregroundStyle(by: .value("k", b.k)).cornerRadius(2)
                    }
                    if let h = hover, let s, let i = bucketIndex(u.ts, h) {
                        RuleMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(u.ts[i])), unit: unitOf(u.bucket)))
                            .foregroundStyle(T.axis.opacity(0.35))
                            .annotation(position: .trailing, alignment: .top, spacing: 8,
                                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                Tooltip(title: timeLabel(Date(timeIntervalSince1970: TimeInterval(u.ts[i])), u.bucket),
                                        rows: [("下载", C_RX, bytes(s.rx[i])), ("上传", C_TX, bytes(s.tx[i]))],
                                        total: bytes(s.rx[i] + s.tx[i]))
                            }
                    }
                }
                .chartForegroundStyleScale(domain: ["下载", "上传"], range: [C_RX, C_TX])
                .chartLegend(.hidden)
                .chartYAxis { yAxis { bytes($0) } }
                .chartXScale(domain: xDomain(u))
                .chartXAxis { xAxis(u.bucket, span: spanOf(u)) }
                .chartXSelection(value: $hover)
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func make(_ u: Usage, _ s: Series?) -> [B] {
        guard let s else { return [] }
        var out: [B] = []
        for (i, t) in u.ts.enumerated() {
            let d = Date(timeIntervalSince1970: TimeInterval(t))
            if s.rx[i] > 0 { out.append(B(id: "r\(i)", d: d, k: "下载", v: s.rx[i])) }
            if s.tx[i] > 0 { out.append(B(id: "t\(i)", d: d, k: "上传", v: s.tx[i])) }
        }
        return out
    }
}

// MARK: - 流量提醒设置

struct SettingsDialog: View {
    @EnvironmentObject var store: Store
    @AppStorage("dailyOn") private var dailyOn = true
    @AppStorage("dailyGB") private var dailyGB = 1.0
    @AppStorage("monthlyOn") private var monthlyOn = false
    @AppStorage("monthlyGB") private var monthlyGB = 30.0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "bell.badge").foregroundStyle(SLOTS[7])
                Text("流量提醒").font(.system(size: 14, weight: .semibold))
                Spacer()
                WebButton(title: "完成") { store.showSettings = false; Task { await store.refreshSummary() } }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            HLine()
            VStack(alignment: .leading, spacing: 14) {
                row(on: $dailyOn, gb: $dailyGB, label: "每天超过", used: store.summary.map { $0.today.rx + $0.today.tx })
                row(on: $monthlyOn, gb: $monthlyGB, label: "每月超过", used: store.summary.map { $0.month.rx + $0.month.tx })
                Text("超过上限时会弹出提醒窗口（每天、每月各提醒一次），菜单栏上的数字会变成红色。统计口径和“今日总量”一致：下载 + 上传，不含代理进程的转发流量。")
                    .font(.system(size: 12)).foregroundStyle(T.text2).fixedSize(horizontal: false, vertical: true)
                HStack {
                    WebButton(title: "测试提醒") { store.showSettings = false; store.testAlert() }
                    Spacer()
                }
            }
            .padding(18)
        }
        .foregroundStyle(T.text)
        .frame(width: 440)
        .background(RoundedRectangle(cornerRadius: 12).fill(T.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(T.border))
    }

    func row(on: Binding<Bool>, gb: Binding<Double>, label: String, used: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle(label, isOn: on).toggleStyle(.checkbox).font(.system(size: 13))
                TextField("", value: gb, format: .number.precision(.fractionLength(0...2)))
                    .textFieldStyle(.roundedBorder).frame(width: 70).multilineTextAlignment(.trailing)
                    .disabled(!on.wrappedValue)
                Text("GB 时提醒").font(.system(size: 13))
                Spacer()
                if let used {
                    Text("已用 \(big(used))").font(.system(size: 12)).foregroundStyle(T.text2)
                }
            }
            HStack(spacing: 6) {
                ForEach([0.5, 1, 2, 5, 10, 30, 100], id: \.self) { v in
                    Button { gb.wrappedValue = v; on.wrappedValue = true } label: {
                        Text(v < 1 ? "\(Int(v * 1024)) MB" : "\(Int(v)) GB").font(.system(size: 11))
                            .foregroundStyle(gb.wrappedValue == v ? T.text : T.text2)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(gb.wrappedValue == v ? T.surface2 : T.page))
                    }.buttonStyle(.plain)
                }
            }.padding(.leading, 22)
        }
    }
}

// MARK: - root (the web page's header + main)

struct NavTabs: View {
    @Binding var tab: String
    var body: some View {
        HStack(spacing: 4) {
            ForEach([("live", "实时"), ("history", "历史"), ("rank", "排行")], id: \.0) { t, label in
                let on = t == tab
                Button { tab = t } label: {
                    Text(label).font(.system(size: 13, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? T.text : T.text2)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? T.surface2 : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: Store
    @AppStorage("tab") private var tab = "live"

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(T.border).frame(height: 1)
            ScrollView {
                Group {
                    if !store.online {
                        offline
                    } else if tab == "history" {
                        HistTab()
                    } else if tab == "rank" {
                        RankTab()
                    } else {
                        LiveTab()
                    }
                }
                .padding(14)
            }
            .background(T.page)
        }
        .overlay {
            if let a = store.detail {
                ZStack {
                    Color.black.opacity(0.35).onTapGesture { store.detail = nil }
                    DetailDialog(app: a).id(a.id)
                }
            } else if store.showSettings {
                ZStack {
                    Color.black.opacity(0.35).onTapGesture { store.showSettings = false }
                    SettingsDialog()
                }
            }
        }
        .frame(width: PANEL.width, height: PANEL.height)
        .background(T.page)
        .onExitCommand { store.detail = nil; store.showSettings = false }
    }

    var header: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                Circle().fill(store.online ? T.live : T.axis).frame(width: 8, height: 8)
                Text("网络流量监控").font(.system(size: 15, weight: .semibold)).foregroundStyle(T.text)
            }
            NavTabs(tab: $tab)
            Spacer()
            HStack(spacing: 12) {
                (Text("↓ ").foregroundColor(T.text2) + Text(bigRate(store.live?.total.rx ?? 0)).fontWeight(.semibold))
                (Text("↑ ").foregroundColor(T.text2) + Text(bigRate(store.live?.total.tx ?? 0)).fontWeight(.semibold))
            }
            .font(.system(size: 13)).monospacedDigit().foregroundStyle(T.text)
            Menu {
                Button("流量提醒设置…") { store.showSettings = true }
                Button("在浏览器中打开") { NSWorkspace.shared.open(URL(string: BASE + "/")!) }
                Divider()
                Button("退出") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(T.text2)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 16).frame(height: 48)
        .background(T.surface)
    }

    var offline: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(SLOTS[3])
            Text("采集程序未运行").font(.system(size: 14, weight: .semibold)).foregroundStyle(T.text)
            Text("127.0.0.1:8787 无响应。运行 scripts/install.sh 安装后台采集服务。")
                .font(.system(size: 12)).foregroundStyle(T.text2)
        }
        .frame(maxWidth: .infinity).padding(.top, 200)
    }
}

// MARK: - app delegate

final class Controller: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    var store: Store!

    func applicationDidFinishLaunching(_ n: Notification) {
        // one instance only: opening the app again (Launchpad, Finder) just shows the panel
        let me = NSRunningApplication.current
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != me }) {
            DistributedNotificationCenter.default().postNotificationName(.init("local.netmon.show"), object: nil)
            exit(0)
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("local.netmon.show"), object: nil, queue: .main) { [weak self] _ in
            self?.show()
        }

        Limits.register()
        store = MainActor.assumeIsolated { Store() }
        if let b = status.button {
            let img = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "网络流量")
            img?.isTemplate = true
            b.image = img?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            b.imagePosition = .imageLeading
            b.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            b.title = " –"
            b.target = self
            b.action = #selector(toggle)
        }
        MainActor.assumeIsolated {
            store.onTitle = { [weak self] title, tip, over in
                guard let b = self?.status.button else { return }
                if over {
                    b.attributedTitle = NSAttributedString(string: title, attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                        .foregroundColor: NSColor.systemRed])
                    b.contentTintColor = .systemRed
                } else {
                    b.title = title
                    b.contentTintColor = nil
                }
                b.toolTip = tip
            }
            store.onAlert = { [weak self] title, body in self?.strongAlert(title, body) }
        }
        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = PANEL
        popover.delegate = self
        let host = NSHostingController(rootView: RootView().environmentObject(store))
        host.sizingOptions = []
        host.view.frame = NSRect(origin: .zero, size: PANEL)
        popover.contentViewController = host
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(); return false
    }

    /// Strong alert: a critical dialog in front of every app, with a sound.
    func strongAlert(_ title: String, _ body: String) {
        if popover.isShown { popover.performClose(nil) }
        NSSound(named: "Sosumi")?.play()
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = title
        a.informativeText = body
        a.icon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular).applying(.init(paletteColors: [.systemOrange])))
        a.addButton(withTitle: "查看明细")
        a.addButton(withTitle: "知道了")
        a.window.level = .floating
        if a.runModal() == .alertFirstButtonReturn {
            MainActor.assumeIsolated { UserDefaults.standard.set("rank", forKey: "tab") }
            show()
        }
    }

    @objc func toggle() { popover.isShown ? popover.performClose(nil) : show() }

    func show() {
        guard let b = status.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)   // lets the search field take keyboard input
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidShow(_ n: Notification) { MainActor.assumeIsolated { store.shown() } }
    func popoverDidClose(_ n: Notification) { MainActor.assumeIsolated { store.hidden(); store.detail = nil } }
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
