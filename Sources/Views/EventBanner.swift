import SwiftUI

/// Raid, poll, prediction and channel points, shown above chat.
struct EventBanner: View {
    @ObservedObject var hermes: HermesClient
    var raidOnly = false
    let openRaid: (HermesClient.Raid) -> Void
    @AppStorage("chat.followRaids") private var followRaids = false
    @ObservedObject private var auth = AuthStore.shared

    var body: some View {
        VStack(spacing: 6) {
            if let raid = hermes.raid { raidCard(raid) }
            if !raidOnly {
                if let poll = hermes.poll { pollCard(poll) }
                if let p = hermes.prediction { predictionCard(p) }
                if auth.isLoggedIn, let balance = hermes.pointsBalance { pointsRow(balance) }
            }
        }
        .padding(.horizontal, raidOnly ? 0 : 10)
        .padding(.vertical, (hermes.raid != nil || hermes.poll != nil || hermes.prediction != nil) && !raidOnly ? 6 : 0)
        .onChange(of: hermes.raid?.started) { started in
            if started == true, followRaids, let raid = hermes.raid { openRaid(raid) }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content, close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) { content() }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topTrailing) {
                Button(action: close) { Image(systemName: "xmark").font(.caption.bold()) }
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
    }

    private func raidCard(_ raid: HermesClient.Raid) -> some View {
        card({
            HStack(spacing: 10) {
                Avatar(url: raid.targetImage, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(raid.started ? "Raided \(raid.targetName)" : "Raiding \(raid.targetName)")
                        .font(.subheadline.weight(.semibold))
                    Text("\(Fmt.viewers(raid.viewers)) viewers")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Join") { openRaid(raid) }
                    .buttonStyle(.borderedProminent)
                    .padding(.trailing, 16)
            }
        }, close: { hermes.raid = nil })
    }

    private func pollCard(_ poll: HermesClient.Poll) -> some View {
        card({
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill")
                Text(poll.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            }
            .padding(.trailing, 20)
            ForEach(poll.choices) { c in
                bar(c.title, value: c.votes, total: poll.total, detail: "\(c.votes)")
            }
            status(open: poll.isOpen, until: poll.endsAt, closedText: "Poll ended · \(poll.total) votes")
        }, close: { hermes.poll = nil })
    }

    private func predictionCard(_ p: HermesClient.Prediction) -> some View {
        card({
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                Text(p.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            }
            .padding(.trailing, 20)
            ForEach(p.outcomes) { o in
                bar((o.won ? "🏆 " : "") + o.title, value: o.points, total: p.totalPoints,
                    detail: "\(Fmt.viewers(o.points)) pts · \(o.votes)")
            }
            status(open: p.status == "ACTIVE", until: p.locksAt,
                   closedText: p.status == "RESOLVED" ? "Prediction resolved" : "Predictions locked")
        }, close: { hermes.prediction = nil })
    }

    private func bar(_ title: String, value: Int, total: Int, detail: String) -> some View {
        let f = total > 0 ? Double(value) / Double(total) : 0
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption).lineLimit(1)
                Spacer()
                Text("\(Int((f * 100).rounded()))% · \(detail)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(Color.accentColor).frame(width: g.size.width * f)
                }
            }
            .frame(height: 5)
        }
    }

    @ViewBuilder
    private func status(open: Bool, until: Date?, closedText: String) -> some View {
        if open, let until, until > Date() {
            Text(timerInterval: Date()...until, countsDown: true)
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        } else if !open {
            Text(closedText).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func pointsRow(_ balance: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.hexagongrid.fill").foregroundStyle(.tint)
            Text("\(Fmt.viewers(balance)) channel points").font(.caption)
            if let note = hermes.pointsNote {
                Text(note).font(.caption.weight(.semibold)).foregroundColor(.green)
            }
            Spacer()
        }
    }
}
