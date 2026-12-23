import AppKit
import Observation
import SwiftUI

// MARK: Zählung

/// Was im Postfach passiert: eingegangene, erledigte und gesendete Mails pro Tag.
/// Grundlage für die Begrüßung, den Wochenrückblick und den Kontext beim Absender.
@MainActor
@Observable
final class ActivityLog {
    static let shared = ActivityLog()

    struct Fast: Codable, Hashable {
        var minutes: Double
        var name: String
    }

    struct Day: Codable {
        var received = 0
        var handled = 0
        var sent = 0
        var admitted = 0
        var rejected = 0
        var replyMinutes: [Double] = []
        var fastest: Fast?
        var senders: [String: Int] = [:]
        /// Wie oft der Posteingang leer wurde (optional: ältere Dateien haben das Feld nicht).
        var inboxZero: Int?
    }

    struct Arrival: Codable {
        let key: String
        let sender: String
        let date: Date
    }

    private struct Stored: Codable {
        var days: [String: Day] = [:]
        var arrivals: [Arrival] = []
        var names: [String: String] = [:]
        var since: Date = .now
    }

    private(set) var days: [String: Day] = [:]
    @ObservationIgnored private(set) var arrivals: [Arrival] = []
    @ObservationIgnored private var arrivalKeys: Set<String> = []
    @ObservationIgnored private(set) var names: [String: String] = [:]
    /// Seit wann gezählt wird (für den Hinweis im Rückblick).
    private(set) var since: Date = .now

    @ObservationIgnored private let url = AppPaths.file("activity.json")
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    static var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "de_DE")
        c.firstWeekday = 2
        c.minimumDaysInFirstWeek = 4
        return c
    }()

    private init() {
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Stored.self, from: d) {
            days = s.days
            arrivals = s.arrivals
            names = s.names
            since = s.since
        } else {
            save()
        }
        arrivalKeys = Set(arrivals.map(\.key))
    }

    static func dayKey(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func bump(_ date: Date = .now, _ change: (inout Day) -> Void) {
        let k = Self.dayKey(date)
        var d = days[k] ?? Day()
        change(&d)
        days[k] = d
        save()
    }

    /// Neue Mail im Posteingang gesehen. Jede Mail zählt nur einmal (am Tag ihres Eingangs).
    func recordArrival(key: String, sender: String, name: String?, date: Date) {
        guard !arrivalKeys.contains(key), date > Date.now.addingTimeInterval(-14 * 86400) else { return }
        let addr = sender.lowercased()
        arrivalKeys.insert(key)
        arrivals.append(Arrival(key: key, sender: addr, date: date))
        if let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty, n.lowercased() != addr { names[addr] = n }
        bump(date) { $0.received += 1; $0.senders[addr, default: 0] += 1 }
    }

    func handled(_ n: Int) {
        guard n > 0 else { return }
        bump { $0.handled += n }
    }

    /// Mail gesendet; bei einer Antwort zählt die Zeit seit Eingang der Originalmail.
    func sent(replyTo original: Message?) {
        bump { d in
            d.sent += 1
            guard let o = original, let r = o.receivedDateTime else { return }
            let minutes = Date.now.timeIntervalSince(r) / 60
            guard minutes > 0, minutes < 14 * 24 * 60 else { return }
            d.replyMinutes.append(minutes)
            if minutes < (d.fastest?.minutes ?? .infinity) {
                d.fastest = Fast(minutes: minutes, name: o.from?.display ?? "")
            }
        }
    }

    /// Posteingang leer bekommen. Liefert, wie oft heute schon.
    @discardableResult
    func inboxZero() -> Int {
        var n = 0
        bump { d in d.inboxZero = (d.inboxZero ?? 0) + 1; n = d.inboxZero! }
        return n
    }

    /// Tage in Folge (bis heute), an denen der Posteingang mindestens einmal leer war.
    /// Wochenenden ohne Leerstand unterbrechen die Serie nicht.
    var inboxZeroStreak: Int {
        let cal = Self.calendar
        var day = cal.startOfDay(for: .now)
        // Heute noch nicht geschafft: Die Serie von gestern gilt trotzdem noch.
        if (days[Self.dayKey(day)]?.inboxZero ?? 0) == 0 { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var n = 0
        for _ in 0..<120 {
            if (days[Self.dayKey(day)]?.inboxZero ?? 0) > 0 { n += 1 }
            else if !cal.isDateInWeekend(day) { break }
            day = cal.date(byAdding: .day, value: -1, to: day)!
        }
        return n
    }

    func today() -> Day { days[Self.dayKey(.now)] ?? Day() }

    func gateDecision(trust: Bool) {
        bump { if trust { $0.admitted += 1 } else { $0.rejected += 1 } }
    }

    /// Mails eines Absenders seit `date`.
    func arrivals(from addr: String, since date: Date) -> Int {
        let a = addr.lowercased()
        return arrivals.lazy.filter { $0.sender == a && $0.date >= date }.count
    }

    func arrivals(since date: Date) -> [Arrival] { arrivals.filter { $0.date > date } }

    private func save() {
        saveTask?.cancel()
        // Alte Daten nicht ewig mitschleppen.
        let cutoff = Self.dayKey(Date.now.addingTimeInterval(-120 * 86400))
        let arrivalCutoff = Date.now.addingTimeInterval(-21 * 86400)
        if arrivals.first.map({ $0.date < arrivalCutoff }) == true {
            arrivals.removeAll { $0.date < arrivalCutoff }
            arrivalKeys = Set(arrivals.map(\.key))
        }
        let s = Stored(days: days.filter { $0.key >= cutoff }, arrivals: arrivals, names: names, since: since)
        let url = url
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
        }
    }

    // MARK: Wochenzahlen

    struct Week: Identifiable, Equatable {
        struct Sender: Equatable { let address: String; let name: String; let count: Int }
        var id: Date { start }
        let start: Date
        let end: Date
        var received = 0, handled = 0, sent = 0, admitted = 0, rejected = 0, inboxZero = 0
        var avgReply: Double?
        var fastest: Fast?
        var topSenders: [Sender] = []
        var perDay: [(date: Date, count: Int)] = []
        var previousReceived = 0
        var previousHandled = 0
        var trackingSince: Date

        static func == (a: Week, b: Week) -> Bool { a.start == b.start && a.received == b.received && a.sent == b.sent }

        var busiest: (date: Date, count: Int)? { perDay.max { $0.count < $1.count }.flatMap { $0.count > 0 ? $0 : nil } }
    }

    func week(containing date: Date, isOwn: (String) -> Bool = { _ in false }) -> Week {
        let cal = Self.calendar
        let iv = cal.dateInterval(of: .weekOfYear, for: date)!
        var w = Week(start: iv.start, end: iv.end.addingTimeInterval(-1), trackingSince: since)
        var replies: [Double] = []
        var senders: [String: Int] = [:]
        for i in 0..<7 {
            let day = cal.date(byAdding: .day, value: i, to: iv.start)!
            let d = days[Self.dayKey(day)] ?? Day()
            w.received += d.received
            w.handled += d.handled
            w.sent += d.sent
            w.admitted += d.admitted
            w.rejected += d.rejected
            w.inboxZero += d.inboxZero ?? 0
            replies += d.replyMinutes
            if let f = d.fastest, f.minutes < (w.fastest?.minutes ?? .infinity) { w.fastest = f }
            for (a, n) in d.senders { senders[a, default: 0] += n }
            w.perDay.append((day, d.received))
            let prev = days[Self.dayKey(cal.date(byAdding: .day, value: i - 7, to: iv.start)!)] ?? Day()
            w.previousReceived += prev.received
            w.previousHandled += prev.handled
        }
        if !replies.isEmpty { w.avgReply = replies.reduce(0, +) / Double(replies.count) }
        w.topSenders = senders
            .filter { !AddressBook.isAutomated($0.key) && !isOwn($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(3)
            .map { Week.Sender(address: $0.key, name: names[$0.key] ?? $0.key, count: $0.value) }
        return w
    }

    static func duration(_ minutes: Double) -> String {
        if minutes < 1 { return "unter 1 Minute" }
        if minutes < 60 { return "\(Int(minutes.rounded())) Min." }
        if minutes < 48 * 60 {
            let h = minutes / 60
            return h < 10 ? "\(String(format: "%.1f", h).replacingOccurrences(of: ".", with: ",")) Std." : "\(Int(h.rounded())) Std."
        }
        return "\(Int((minutes / 1440).rounded())) Tage"
    }
}

// MARK: Begrüßung und Rückblick auslösen

struct Greeting: Identifiable, Equatable {
    let id = UUID()
    let emoji: String
    let title: String
    let line: String
    let extra: String?
}

extension AppModel {
    /// Nach jeder Posteingangsprüfung: nach längerer Pause begrüßen, am Freitag den Wochenrückblick zeigen.
    func afterInboxScan() {
        guard NSApp.isActive else { return }
        let now = Date.now
        let key = "lastPresence"
        let last = UserDefaults.standard.object(forKey: key) as? Date
        UserDefaults.standard.set(now, forKey: key)
        if last == nil || now.timeIntervalSince(last!) >= 3 * 3600 {
            greeting = makeGreeting(since: last ?? now.addingTimeInterval(-12 * 3600))
            let g = greeting
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                if self?.greeting == g, self?.greetingHovered == false { self?.greeting = nil }
            }
            return
        }
        maybeShowWeeklyReview()
    }

    func makeGreeting(since: Date, now: Date = .now) -> Greeting {
        let cal = ActivityLog.calendar
        let h = cal.component(.hour, from: now)
        let wd = cal.component(.weekday, from: now) // 1 = Sonntag, 2 = Montag … 6 = Freitag
        let first = myName.split(separator: " ").first.map(String.init) ?? ""
        let you = first.isEmpty ? "" : ", \(first)"
        let (emoji, hello): (String, String) = switch h {
        case 5..<11: wd == 2 ? ("☀️", "Guten Start in die Woche") : ("☀️", "Guten Morgen")
        case 11..<14: ("🍽️", "Mahlzeit")
        case 14..<18: ("🌤️", "Hallo")
        case 18..<23: ("🌇", "Guten Abend")
        default: ("🌙", "Na, noch wach")
        }
        let title = hello + you + (h >= 23 || h < 5 ? "?" : "!")

        let new = ActivityLog.shared.arrivals(since: since)
        let known = new.filter { (addressBook.contacts[$0.sender]?.sentCount ?? 0) > 0 }.count
        let sinceText = Self.sinceText(since, now: now)
        var line: String
        switch new.count {
        case 0: line = "Seit \(sinceText) ist nichts Neues gekommen. Herrlich ruhig."
        case 1: line = "Seit \(sinceText) ist 1 neue Mail gekommen"
        default: line = "Seit \(sinceText) sind \(new.count) neue Mails gekommen"
        }
        if new.count > 0 {
            line += known == 0 ? "." : known == new.count
                ? (new.count == 1 ? ", von jemandem, dem du schreibst." : ", alle von Leuten, denen du schreibst.")
                : ", \(known) davon von Leuten, denen du schreibst."
        }

        let unread = unifiedUnread
        var extra: String?
        if wd == 6, h >= 12 {
            extra = unread == 0 ? "Posteingang leer. Schönes Wochenende! 🎉"
                                : "Nur noch \(unread) ungelesen, dann ist Wochenende."
        } else if unread > 0 {
            extra = "Im Posteingang \(unread == 1 ? "wartet 1 ungelesene Mail" : "warten \(unread) ungelesene Mails")."
        }
        if !gateQueue.isEmpty {
            let n = gateQueue.count
            extra = [extra, "\(n == 1 ? "1 Unbekannter klopft" : "\(n) Unbekannte klopfen") beim Türsteher."]
                .compactMap { $0 }.joined(separator: " ")
        }
        return Greeting(emoji: emoji, title: title, line: line, extra: extra)
    }

    /// „heute 7:30 Uhr“, „gestern Abend“, „Montag“, „3. Dezember“.
    static func sinceText(_ d: Date, now: Date) -> String {
        let cal = ActivityLog.calendar
        if cal.isDate(d, inSameDayAs: now) { return d.formatted(date: .omitted, time: .shortened) + " Uhr" }
        if cal.isDateInYesterday(d) {
            let h = cal.component(.hour, from: d)
            return h >= 17 ? "gestern Abend" : h < 12 ? "gestern Morgen" : "gestern"
        }
        let daysAgo = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day ?? 0
        if daysAgo < 7 { return d.formatted(.dateTime.weekday(.wide).locale(Locale(identifier: "de_DE"))) }
        return d.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "de_DE")))
    }

    /// Freitag ab Mittag (und am Wochenende) einmal pro Woche; montags bis donnerstags die Vorwoche, falls verpasst.
    func maybeShowWeeklyReview() {
        guard weeklyReview == nil, greeting == nil, gateQueue.isEmpty else { return }
        let cal = ActivityLog.calendar
        let now = Date.now
        let wd = cal.component(.weekday, from: now)
        let h = cal.component(.hour, from: now)
        let target: Date
        if wd == 6 ? h >= 12 : (wd == 7 || wd == 1) { target = now }
        else { target = cal.date(byAdding: .day, value: -7, to: now)! }
        let w = ActivityLog.shared.week(containing: target, isOwn: { self.ownAddresses.contains($0) })
        let key = ActivityLog.dayKey(w.start)
        guard UserDefaults.standard.string(forKey: "weeklyReviewShown") != key,
              w.received + w.sent + w.handled > 0, w.trackingSince < w.end else { return }
        // Vorwoche nur nachholen, wenn sie wirklich gezählt wurde.
        if target != now, w.trackingSince > w.start.addingTimeInterval(3 * 86400) { return }
        UserDefaults.standard.set(key, forKey: "weeklyReviewShown")
        weeklyReview = w
    }

    func showWeeklyReview(weekOf date: Date = .now) {
        weeklyReview = ActivityLog.shared.week(containing: date, isOwn: { self.ownAddresses.contains($0) })
    }
}

// MARK: Begrüßung

struct GreetingBanner: View {
    let model: AppModel
    let greeting: Greeting
    @State private var appeared = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(greeting.emoji)
                .font(.system(size: 38))
                .rotationEffect(.degrees(appeared ? 0 : -30))
                .scaleEffect(appeared ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 4) {
                Text(greeting.title)
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text(greeting.line)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let e = greeting.extra {
                    Text(e)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button { model.greeting = nil } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Schließen")
        }
        .padding(18)
        .frame(width: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.25)))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .padding(.top, 14)
        .onHover { model.greetingHovered = $0; if !$0 { scheduleClose() } }
        .onTapGesture { model.greeting = nil }
        .onAppear {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.55).delay(0.15)) { appeared = true }
        }
    }

    private func scheduleClose() {
        let g = greeting
        Task {
            try? await Task.sleep(for: .seconds(6))
            if model.greeting == g, !model.greetingHovered { model.greeting = nil }
        }
    }
}

// MARK: Wochenrückblick

struct WeeklyReviewView: View {
    let model: AppModel
    @State var week: ActivityLog.Week
    @Environment(\.dismiss) private var dismiss
    @State private var shown = false

    private let de = Locale(identifier: "de_DE")

    var body: some View {
        VStack(spacing: 18) {
            header
            HStack(spacing: 12) {
                tile("📥", "\(week.received)", "eingegangen", trend(week.received, week.previousReceived))
                tile("✅", "\(week.handled)", "erledigt", trend(week.handled, week.previousHandled))
                tile("✉️", "\(week.sent)", "gesendet", nil)
                tile("⏱️", week.avgReply.map { ActivityLog.duration($0) } ?? "–", "Ø Antwortzeit", nil)
            }
            HStack(alignment: .top, spacing: 14) {
                topSenders
                VStack(alignment: .leading, spacing: 10) {
                    if let b = week.busiest {
                        fact("📈", "Stärkster Tag", "\(b.date.formatted(.dateTime.weekday(.wide).locale(de))) mit \(b.count) Mails")
                    }
                    if let f = week.fastest {
                        fact("⚡️", "Schnellste Antwort", "\(ActivityLog.duration(f.minutes)) an \(f.name)")
                    }
                    if week.inboxZero > 0 {
                        fact("🏁", "Posteingang leer", week.inboxZero == 1 ? "1-mal geschafft" : "\(week.inboxZero)-mal geschafft")
                    }
                    if week.admitted + week.rejected > 0 {
                        fact("🚪", "Türsteher", "\(week.admitted) reingelassen, \(week.rejected) abgewiesen")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(verdict)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.vertical, 6)
            if week.trackingSince > week.start {
                Text("Gezählt wird seit \(week.trackingSince.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(de))), die Woche ist also unvollständig.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button { step(-1) } label: { Label("Vorwoche", systemImage: "chevron.left") }
                Button { step(1) } label: { Label("Nächste Woche", systemImage: "chevron.right") }
                    .disabled(week.end > .now)
                Spacer()
                Button("Schön!") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .padding(26)
        .frame(width: 640)
        .scaleEffect(shown ? 1 : 0.92)
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { shown = true } }
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text("🗓️ Deine Woche")
                .font(.system(size: 30, weight: .heavy, design: .rounded))
            Text("\(week.start.formatted(.dateTime.day().month(.wide).locale(de))) – \(week.end.formatted(.dateTime.day().month(.wide).year().locale(de)))")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func tile(_ emoji: String, _ value: String, _ label: String, _ trend: String?) -> some View {
        VStack(spacing: 4) {
            Text(emoji).font(.title2)
            Text(value)
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(trend ?? " ").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
    }

    /// Veränderung zur Vorwoche, nur wenn die Vorwoche Zahlen hat.
    private func trend(_ now: Int, _ before: Int) -> String? {
        guard before > 0 else { return nil }
        let p = Int((Double(now - before) / Double(before) * 100).rounded())
        if p == 0 { return "wie Vorwoche" }
        return p > 0 ? "▲ \(p) % zur Vorwoche" : "▼ \(-p) % zur Vorwoche"
    }

    private var topSenders: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Am meisten geschrieben haben dir").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if week.topSenders.isEmpty {
                Text("Noch niemand.").foregroundStyle(.secondary)
            }
            ForEach(Array(week.topSenders.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 10) {
                    Text(["🥇", "🥈", "🥉"][i])
                    AvatarCircle(address: s.address, name: s.name, size: 28)
                    Text(s.name).lineLimit(1)
                    Spacer()
                    Text("\(s.count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
    }

    private func fact(_ emoji: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(emoji)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(text).font(.callout)
            }
        }
    }

    /// Ein augenzwinkerndes Fazit.
    private var verdict: String {
        let w = week
        if w.received + w.sent + w.handled == 0 { return "Eine stille Woche. Auch mal schön. 🍃" }
        if w.inboxZero >= 5 { return "Posteingang \(w.inboxZero)-mal leer bekommen. Meisterhaft! 🏆" }
        if w.handled >= w.received, w.received >= 10 { return "Mehr erledigt als reingekommen. Stark! 💪" }
        if let a = w.avgReply, a < 60, w.sent >= 5 { return "Blitzantworter der Woche! ⚡️" }
        if w.sent >= 40 { return "Fleißig! \(w.sent) Mails, das ist fast ein Briefträger-Pensum. 📮" }
        if w.rejected >= 5 { return "Der Türsteher hatte gut zu tun. 🚪" }
        if w.received > 0, w.handled * 2 < w.received { return "Da ist noch Luft nach oben. Nächste Woche wird's leichter! 🌱" }
        return "Eine solide Woche. Gönn dir was! ☕️"
    }

    private func step(_ weeks: Int) {
        let d = ActivityLog.calendar.date(byAdding: .day, value: 7 * weeks, to: week.start)!
        let own = model.ownAddresses
        withAnimation(.easeInOut(duration: 0.2)) {
            week = ActivityLog.shared.week(containing: d, isOwn: { own.contains($0) })
        }
    }
}

// MARK: Kontext beim Absender

/// Was MiniMail über frühere Mails mit einer Adresse weiß.
struct SenderHistory: Equatable {
    var lastReceived: Date?
    var lastSent: Date?
    /// Ganzes Postfach durchsucht (Exchange). Bei IMAP nur Posteingang und Gesendet:
    /// dann keine Aussage „erste Mail“.
    var complete: Bool
}

extension AppModel {
    /// Letzte frühere Mail von und an diese Adresse (vor `date`), über die Suche des Servers.
    func senderHistory(_ addr: String, before date: Date, in mb: Mailbox) async -> SenderHistory? {
        let key = "\(mb.id)|\(addr)|\(Int(date.timeIntervalSince1970))"
        if let h = senderHistoryCache[key] { return h }
        let a = addr.replacingOccurrences(of: "\"", with: "")
        let limit = date.addingTimeInterval(-60)
        func latest(_ r: GraphList<Message>?) -> Date? {
            r?.value.compactMap(\.receivedDateTime).filter { $0 < limit }.max()
        }
        let select = ("$select", "id,receivedDateTime")
        var received: GraphList<Message>?
        var sent: GraphList<Message>?
        let complete: Bool
        do {
            if mb.isIMAP {
                guard let inbox = wellKnown[mb.id]?["inbox"] else { return nil }
                received = try await graph.get("\(mb.id)/mailFolders/\(inbox)/messages",
                                               query: [("$top", "60"), select, ("x-from", a)])
                if let s = wellKnown[mb.id]?["sentitems"] {
                    sent = try? await graph.get("\(mb.id)/mailFolders/\(s)/messages",
                                                query: [("$top", "60"), select, ("x-to", a)])
                }
                complete = false
            } else {
                received = try await graph.get("\(mb.id)/messages",
                                               query: [("$top", "25"), select, ("$search", "\"from:\(a)\"")])
                sent = try? await graph.get("\(mb.id)/mailFolders/sentitems/messages",
                                            query: [("$top", "25"), select, ("$search", "\"to:\(a)\"")])
                complete = sent != nil
            }
        } catch { return nil }
        let h = SenderHistory(lastReceived: latest(received), lastSent: latest(sent), complete: complete)
        senderHistoryCache[key] = h
        return h
    }
}

/// Kleine Hinweise unter der Absenderadresse: Geburtstag, letzter Kontakt, Mails diese Woche usw.
struct SenderContextChips: View {
    let model: AppModel
    let address: String
    let date: Date?
    @State private var history: SenderHistory?

    private let de = Locale(identifier: "de_DE")

    var body: some View {
        let chips = chips()
        if !chips.isEmpty {
            HStack(spacing: 6) {
                ForEach(chips, id: \.text) { c in
                    Text("\(c.emoji) \(c.text)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .foregroundStyle(c.color)
                        .background(c.color.opacity(0.12), in: Capsule())
                        .help(c.help ?? c.text)
                }
            }
            .padding(.top, 2)
            .transition(.opacity)
        }
        Color.clear.frame(height: 0)
            .task(id: "\(address)|\(date?.timeIntervalSince1970 ?? 0)") {
                history = nil
                guard address.contains("@"), let date,
                      let mb = model.detailMailbox ?? model.selection.flatMap({ $0.isUnified ? nil : $0.mailbox }),
                      !model.ownAddresses.contains(address) else { return }
                let h = await model.senderHistory(address, before: date, in: mb)
                withAnimation(.easeOut(duration: 0.2)) { history = h }
            }
    }

    private struct Chip { let emoji: String; let text: String; let color: Color; var help: String? = nil }

    private func chips() -> [Chip] {
        guard address.contains("@"), !model.ownAddresses.contains(address) else { return [] }
        var out: [Chip] = []
        let cal = ActivityLog.calendar
        let now = Date.now

        if let p = ChurchToolsCache.shared.cached(address) ?? nil, let b = birthday(p) { out.append(b) }

        let sentCount = model.addressBook.contacts[address]?.sentCount ?? 0
        if let h = history {
            let last = [h.lastReceived, h.lastSent].compactMap { $0 }.max()
            if let last, let mail = date {
                let days = mail.timeIntervalSince(last) / 86400
                if days >= 365 {
                    let y = Int(days / 365)
                    out.append(Chip(emoji: "⏳", text: "Erste Mail seit über \(y == 1 ? "einem Jahr" : "\(y) Jahren")", color: .orange,
                                    help: "Letzter Kontakt: \(last.formatted(date: .long, time: .omitted))"))
                } else if days >= 45 {
                    let sameYear = cal.component(.year, from: last) == cal.component(.year, from: now)
                    let when = sameYear ? last.formatted(.dateTime.month(.wide).locale(de))
                                        : last.formatted(.dateTime.month(.wide).year().locale(de))
                    out.append(Chip(emoji: "⏳", text: "Letzter Kontakt im \(when)", color: .orange))
                }
            } else if last == nil, h.complete, sentCount == 0 {
                out.append(Chip(emoji: "✨", text: "Erste Mail von dieser Adresse", color: .purple))
            }
        }

        if sentCount > 0 {
            out.append(Chip(emoji: "✉️", text: sentCount == 1 ? "1 Mail von dir" : "\(sentCount) Mails von dir", color: .blue,
                            help: "So oft hast du an diese Adresse geschrieben"))
        }

        let weekStart = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        let thisWeek = ActivityLog.shared.arrivals(from: address, since: weekStart)
        if thisWeek >= 3 {
            out.append(Chip(emoji: "📬", text: "\(thisWeek) Mails diese Woche", color: .teal))
        }

        if let t = SenderGateStore.shared.trusted[address], now.timeIntervalSince(t) < 14 * 86400,
           (history?.lastReceived ?? .distantPast) < t {
            out.append(Chip(emoji: "🤝", text: "Vom Türsteher reingelassen", color: .green,
                            help: "Am \(t.formatted(date: .long, time: .shortened))"))
        }
        return Array(out.prefix(4))
    }

    /// Geburtstag aus ChurchTools, wenn er gestern war oder in den nächsten zwei Wochen ist.
    private func birthday(_ p: CTPerson) -> Chip? {
        guard let s = p.birthday?.prefix(10), s.count == 10 else { return nil }
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let cal = ActivityLog.calendar
        let today = cal.startOfDay(for: .now)
        let year = cal.component(.year, from: today)
        func on(_ y: Int) -> Date? { cal.date(from: DateComponents(year: y, month: parts[1], day: parts[2])) }
        guard let thisYear = on(year) else { return nil }
        var next = thisYear
        var diff = cal.dateComponents([.day], from: today, to: next).day ?? 0
        if diff < -1, let n = on(year + 1) {
            next = n
            diff = cal.dateComponents([.day], from: today, to: n).day ?? 0
        }
        guard diff >= -1, diff <= 14 else { return nil }
        let turns = parts[0] > 1900 ? cal.component(.year, from: next) - parts[0] : nil
        let text: String = switch diff {
        case -1: "Hatte gestern Geburtstag" + (turns.map { " (\($0))" } ?? "")
        case 0: "Hat heute Geburtstag" + (turns.map { ", wird \($0)" } ?? "")
        case 1: "Hat morgen Geburtstag" + (turns.map { ", wird \($0)" } ?? "")
        case 2...6: "Hat am \(next.formatted(.dateTime.weekday(.wide).locale(de))) Geburtstag"
        default: "Hat am \(next.formatted(.dateTime.day().month(.wide).locale(de))) Geburtstag"
        }
        return Chip(emoji: "🎂", text: text, color: .pink)
    }
}

// MARK: Posteingang leer

struct InboxZeroParty: Identifiable, Equatable {
    let id = UUID()
    let headline: String
    let line: String
    let todayCount: Int
    let streak: Int
}

extension AppModel {
    /// Posteingang (einzeln oder alle) ist gewählt.
    var isInboxSelected: Bool {
        guard let sel = selection else { return false }
        if sel.isUnified { return !unifiedUnreadOnly }
        return wellKnownName(sel.mailbox, sel.folderID) == "inbox"
    }

    /// Die Liste ist gerade leer geworden. Feiern, wenn es ein Posteingang ist (kein Ordnerwechsel, keine Suche)
    /// und auch die Posteingänge aller anderen Konten leer sind.
    func inboxMaybeEmptied() {
        guard searchText.isEmpty, let sel = selection, listSelection == sel else { return }
        if sel.isUnified {
            guard !unifiedUnreadOnly else { return } // „nur ungelesene“ leer heißt nur: alles gelesen
        } else {
            guard wellKnownName(sel.mailbox, sel.folderID) == "inbox" else { return }
        }
        // Nicht zweimal kurz hintereinander (z. B. Mail kommt und geht gleich wieder).
        if let l = lastInboxZero, Date.now.timeIntervalSince(l) < 120 { return }
        let shown = sel.isUnified ? Set(unifiedMailboxes.map(\.id)) : [sel.mailbox.id]
        let others = mailboxes.filter { !shown.contains($0.id) }
        Task { [weak self] in
            guard let self, await self.inboxesEmpty(others) else { return }
            // Inzwischen weitergeklickt oder wieder Post da: nicht feiern.
            guard self.listSelection == sel, self.messages.isEmpty, self.searchText.isEmpty else { return }
            if let l = self.lastInboxZero, Date.now.timeIntervalSince(l) < 120 { return }
            self.celebrateInboxZero()
        }
    }

    private func celebrateInboxZero() {
        lastInboxZero = .now
        let log = ActivityLog.shared
        let n = log.inboxZero()
        let streak = log.inboxZeroStreak
        let handled = log.today().handled
        let headline = [
            "Posteingang leer!", "Inbox Zero!", "Alles erledigt!", "Geschafft!", "Leer. Komplett leer.",
        ].randomElement()!
        var line = handled > 0 ? "Heute \(handled == 1 ? "1 Mail" : "\(handled) Mails") erledigt." : "Nichts mehr offen."
        if n > 1 { line += " Schon zum \(n). Mal heute!" }
        inboxZero = InboxZeroParty(headline: headline, line: line, todayCount: n, streak: streak)
        if SenderGateStore.shared.sounds { NSSound(named: "Hero")?.play() }
        let id = inboxZero?.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.inboxZero?.id == id { self?.inboxZero = nil }
        }
    }
}

/// Große Feier über dem ganzen Fenster. Klick schließt sie.
struct InboxZeroOverlay: View {
    let model: AppModel
    let party: InboxZeroParty
    @State private var shown = false
    @State private var burst = 0

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.15 : 0)
                .contentShape(Rectangle())
                .onTapGesture { model.inboxZero = nil }
            VStack(spacing: 10) {
                Text("🏝️")
                    .font(.system(size: 72))
                    .rotationEffect(.degrees(shown ? 0 : -25))
                    .scaleEffect(shown ? 1 : 0.3)
                Text(party.headline)
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                Text(party.line)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                if party.streak >= 2 {
                    Text("🔥 \(party.streak) Tage in Folge")
                        .font(.headline)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(.orange.opacity(0.15), in: Capsule())
                        .foregroundStyle(.orange)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 44).padding(.vertical, 30)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
            .scaleEffect(shown ? 1 : 0.7)
            .opacity(shown ? 1 : 0)
            .onTapGesture { model.inboxZero = nil }

            ConfettiBurst(trigger: burst, emojis: ["🎉", "🥳", "✨", "🎊", "🏝️", "☀️", "⭐️", "🏆", "🍹"], count: 40)
                .allowsHitTesting(false)
        }
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.6)) { shown = true }
            burst += 1
            // Zweite Welle, damit es richtig feiert.
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                burst += 1
            }
        }
    }
}

/// Leerer Posteingang in der Liste: statt „Keine E-Mails“ eine kleine Belohnung.
struct InboxEmptyView: View {
    @State private var appeared = false
    private static let lines = [
        "Nichts mehr offen. Genieß den Moment.",
        "Leerer Posteingang, freier Kopf.",
        "Alles erledigt. Zeit für einen Kaffee.",
        "Hier gibt es gerade nichts zu tun.",
    ]
    private let line = lines.randomElement()!

    var body: some View {
        let log = ActivityLog.shared
        let handled = log.today().handled
        let streak = log.inboxZeroStreak
        VStack(spacing: 10) {
            Text("🏝️")
                .font(.system(size: 56))
                .offset(y: appeared ? 0 : 10)
                .animation(.easeInOut(duration: 2).repeatForever(autoreverses: true), value: appeared)
            Text("Posteingang leer")
                .font(.system(.title2, design: .rounded).weight(.bold))
            Text(line)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if handled > 0 {
                Text("Heute \(handled == 1 ? "1 Mail" : "\(handled) Mails") erledigt")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if streak >= 2 {
                Text("🔥 \(streak) Tage in Folge").font(.callout.weight(.semibold)).foregroundStyle(.orange)
            }
        }
        .padding()
        .onAppear { appeared = true }
    }
}
