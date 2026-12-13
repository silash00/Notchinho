import SwiftUI

// MARK: - Card

struct ClaudeCard: View {
    let module: ClaudeUsageModule

    var body: some View {
        HStack(spacing: 14) {
            UsageSection(module: module)
                .contentShape(Rectangle())
                .onTapGesture(perform: module.refreshNow)
                .help("Click to refresh usage")

            Rectangle()
                .fill(.white.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, 2)

            AgentsSection(module: module)
                .frame(width: 230)
        }
        .moduleCardStyle()
    }
}

private struct UsageSection: View {
    let module: ClaudeUsageModule

    var body: some View {
        HStack(spacing: 14) {
            if module.settings.usePlanLimits {
                if let plan = module.plan {
                    LimitColumn(title: "Session", window: plan.session)
                    LimitColumn(title: "Week", window: plan.week)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Plan usage", systemImage: "sparkle")
                            .font(.system(size: 11, weight: .semibold))
                        Text(module.planError?.message ?? "Loading…")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Today")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                Text(module.local.tokensToday.compactTokens)
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                DailyBars(values: module.local.dailyTokens)
            }
            .fixedSize()
            .help(module.local.historyHelp)
        }
    }
}

private struct AgentsSection: View {
    let module: ClaudeUsageModule

    var body: some View {
        if let approval = module.approvals.first {
            VStack(alignment: .leading, spacing: 3) {
                // Shown in full (scaled down rather than truncated): it is what gets approved.
                Text("Allow \(approval.summary)?")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .help(approval.summary)
                HStack(spacing: 6) {
                    Text(approval.project)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        SmallButton(title: "Deny", color: .white.opacity(0.15)) {
                            module.answer(approval.id, allow: false, islandID: approval.islandID)
                        }
                        SmallButton(title: "Allow", color: .blue) {
                            module.answer(approval.id, allow: true, islandID: approval.islandID)
                        }
                    }
                    .armedAfterAppear()
                }
            }
            .id(approval.id) // a new request gets fresh state, so its buttons re-arm
        } else if let pending = module.questions.first {
            QuestionPrompt(module: module, pending: pending)
                .id(pending.id)
        } else if !module.hooksConnected {
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent activity")
                    .font(.system(size: 11, weight: .semibold))
                Text("Connect Claude Code in Settings → Modules")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if module.visibleSessions.isEmpty {
            Label("No active sessions", systemImage: "moon.zzz")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(module.visibleSessions.prefix(2)) { session in
                    SessionRow(session: session)
                        .contentShape(Rectangle())
                        .onTapGesture { module.focusTerminal(session.id) }
                        .help(module.canFocusTerminal(session.id) ? "Click to open the terminal" : "")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SessionRow: View {
    let session: AgentSession

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(session.project)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if !session.subagents.isEmpty {
                Label("\(session.subagents.count)", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .semibold))
                    .labelStyle(CompactLabelStyle())
                    .foregroundStyle(ClaudeUsageModule.accent)
                    .help(session.subagents.values.sorted().joined(separator: "\n"))
                    .fixedSize()
            }
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
        }
    }

    private var color: Color {
        switch session.status {
        case .working: ClaudeUsageModule.accent
        case .waiting: .yellow
        case .finished: .green
        case .failed: .red
        case .idle: .white.opacity(0.4)
        }
    }

    private var detail: String {
        switch session.status {
        case .working(let what): what
        case .waiting(let why): why
        case .finished: "Done · \(session.updatedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))"
        case .failed(let error): error
        case .idle: "Idle"
        }
    }
}

/// "⑂ 2": icon and text tight together.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) {
            configuration.icon
            configuration.title
        }
    }
}

/// A question from Claude, answered with its options (or a menu when they don't fit).
private struct QuestionPrompt: View {
    let module: ClaudeUsageModule
    let pending: PendingQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(pending.question.text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(2)
                .help(pending.question.text)
            HStack(spacing: 6) {
                Text(pending.project)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 4)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        ForEach(pending.question.options, id: \.self) { option in
                            SmallButton(title: option, color: .blue) { answer(option) }
                        }
                        terminalButton
                    }
                    HStack(spacing: 6) {
                        Menu {
                            ForEach(pending.question.options, id: \.self) { option in
                                Button(option) { answer(option) }
                            }
                        } label: {
                            Text("Answer")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(.blue, in: Capsule())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        terminalButton
                    }
                }
                .armedAfterAppear()
            }
        }
    }

    private var terminalButton: some View {
        SmallButton(title: "Terminal", color: .white.opacity(0.15)) {
            module.answerQuestionInTerminal(pending.id, islandID: pending.islandID)
        }
    }

    private func answer(_ option: String) {
        module.answerQuestion(pending.id, with: option, islandID: pending.islandID)
    }
}

/// Tokens per day as tiny bars, today highlighted.
private struct DailyBars: View {
    let values: [Int]

    var body: some View {
        let peak = max(values.max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: 0.5) {
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                Rectangle()
                    .fill(index == values.count - 1 ? ClaudeUsageModule.accent : .white.opacity(0.35))
                    .frame(width: 1.5, height: max(1, 12 * CGFloat(value) / CGFloat(peak)))
            }
        }
        .frame(height: 12, alignment: .bottom)
    }
}

private struct SmallButton: View {
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(color, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct LimitColumn: View {
    let title: String
    let window: ClaudeUsageWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 2)
                Text(window.map { "\(Int($0.percent.rounded()))%" } ?? "–")
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
            .font(.system(size: 11))

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule()
                        .fill(color)
                        .frame(width: proxy.size.width * CGFloat((window?.percent ?? 0) / 100))
                }
            }
            .frame(height: 5)

            Text(window?.resetsAt.map { "resets \(ClaudeUsageModule.resetText($0))" } ?? " ")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var color: Color {
        switch window?.percent ?? 0 {
        case 95...: .red
        case 80...: .orange
        default: ClaudeUsageModule.accent
        }
    }
}

// MARK: - Settings

struct ClaudeSettingsView: View {
    let module: ClaudeUsageModule
    @State private var hookError: String?

    var body: some View {
        @Bindable var settings = module.settings

        Toggle("Connect to Claude Code", isOn: Binding(
            get: { module.hooksConnected },
            set: { connect in
                do {
                    try module.setHooksConnected(connect)
                    hookError = nil
                } catch {
                    hookError = error.localizedDescription
                }
            }
        ))
        Text("Adds Notchinho hooks to ~/.claude/settings.json (a backup is kept as settings.json.before-notchinho). Your other hooks are not changed. Start new Claude Code sessions to pick them up.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if let hookError {
            Text(hookError).font(.caption).foregroundStyle(.red)
        }

        Group {
            Toggle("Approve tool permissions from the notch", isOn: $settings.approvalsInNotch)
            Toggle("Answer Claude's questions from the notch", isOn: $settings.questionsInNotch)
            Toggle("Stay quiet while the session's terminal is in front", isOn: $settings.quietWhenFocused)
            Text("No islands or sounds for a session whose terminal you're already looking at; approvals and questions are asked there. Click a session or its island to bring its terminal to the front.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Show activity beside the notch", isOn: $settings.showActivity)
                .onChange(of: settings.showActivity) { module.settingsChanged() }
            Toggle("Island when Claude is waiting for you", isOn: $settings.notifyWaiting)
            Toggle("Island when a task finishes", isOn: $settings.notifyFinished)
            Stepper("Only for tasks longer than \(Int(settings.minimumTurnSeconds)) s",
                    value: $settings.minimumTurnSeconds, in: 0...300, step: 10)
                .disabled(!settings.notifyFinished)
            Toggle("Play sounds", isOn: $settings.sounds)
        }
        .disabled(!module.hooksConnected)

        Toggle("Show plan limits (session and week)", isOn: $settings.usePlanLimits)
            .onChange(of: settings.usePlanLimits) { module.planSettingChanged() }
        Text("Reads Claude Code's login from the Keychain and asks api.anthropic.com for your usage, like /usage. The endpoint is undocumented and may change. Token counts always come from local transcripts.")
            .font(.caption)
            .foregroundStyle(.secondary)
        Toggle("Alert at 80% and 95%", isOn: $settings.alerts)
            .disabled(!settings.usePlanLimits)
    }
}
