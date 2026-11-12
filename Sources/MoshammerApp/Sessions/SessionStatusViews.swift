#if canImport(UIKit)
import SessionKit
import SwiftUI

extension SessionIndicator {
    /// The dot's colour.
    var color: Color {
        switch self {
        case .connecting: .yellow
        case .connected: .green
        case .reconnecting: .orange
        case .disconnected: .gray
        case .failed: .red
        }
    }
}

/// The connection state over the terminal (ADR 0010): a small chip at the top while
/// something is going on by itself, and a card when the session waits for the user. Neither
/// blocks the terminal: the last screen stays visible (dimmed) and scrollable underneath,
/// and the ⋯ menu stays reachable.
struct SessionStatusOverlay: View {
    @ObservedObject var session: SessionModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            // Once a second while the chip counts ("retry in 5 s", "No contact for 12 s…");
            // otherwise only on state changes.
            if session.chipCounts {
                TimelineView(.periodic(from: .now, by: 1)) { _ in chip }
            } else {
                chip
            }
            if session.hostKeyPrompt == nil, session.passwordPrompt == nil {
                if let message = cardMessage {
                    card(message)
                } else if session.offersRestart {
                    silentServerCard
                }
            }
        }
        .padding(.top, 6)
        .padding(.horizontal, 48)
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.2), value: session.phase)
    }

    private var cardMessage: String? {
        guard session.phase.isSettled else { return nil }
        return session.note ?? session.phase.cardMessage
    }

    @ViewBuilder private var chip: some View {
        if let chip = session.chip(now: .now) {
            Button {
                if chip.tapRetriesMosh {
                    session.retryMosh()
                } else if chip.tapRetries {
                    session.retry()
                }
            } label: {
                HStack(spacing: 6) {
                    if chip.isBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(chip.indicator.color).frame(width: 8, height: 8)
                    }
                    Text(chip.text)
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(chip.tapRetries || chip.tapRetriesMosh)
            .accessibilityLabel(chip.text)
            .accessibilityHint(chip.tapRetriesMosh ? "Tries Mosh again" : chip.tapRetries ? "Retries now" : "")
        }
    }

    /// A Mosh session whose server has been silent for a while although there is a network.
    /// Mosh itself never gives up (the session may come back after hours); behind NAT
    /// nothing tells us when the server is gone for good, so the user can decide.
    private var silentServerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.endpoint)
                .font(.footnote.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Text(
                session.plan.startupCommand == nil
                    ? "The Mosh server does not answer. It may be unreachable for now, or gone. A new session is a new shell; the old one is closed."
                    : "The Mosh server does not answer. It may be unreachable for now, or gone. A new session runs the startup command again."
            )
            .font(.subheadline)
            HStack {
                Button("Keep waiting") { session.dismissRestartOffer() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("New session") { session.startNewSession() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, -36)
    }

    private func card(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.endpoint)
                .font(.footnote.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Text(message)
                .font(.subheadline)
            HStack {
                Button("Close", action: onClose)
                    .buttonStyle(.bordered)
                Spacer()
                Button(session.phase.retryLabel) { session.retry() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, -36)
    }
}

/// OSC 52 with policy `ask`: a card over the terminal, not an alert, so the keyboard stays
/// and the terminal keeps working. It shows the host and the size, never the text.
struct ClipboardPromptView: View {
    let prompt: ClipboardPrompt
    let onAnswer: (ClipboardAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Copy to clipboard?", systemImage: "doc.on.clipboard")
                .font(.headline)
            Text(prompt.message)
                .font(.subheadline)
            // One row where it fits; at large text sizes the buttons stack instead of
            // being squeezed (Dynamic Type, PLAN M10).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    denyButton
                    Spacer(minLength: 0)
                    alwaysButton
                    onceButton
                }
                .lineLimit(1)
                VStack(alignment: .trailing, spacing: 8) {
                    onceButton
                    alwaysButton
                    denyButton
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.subheadline)
        }
        .padding(16)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        // The terminal and the key bar behind the prompt are not reachable with VoiceOver.
        .accessibilityAddTraits(.isModal)
    }

    private var denyButton: some View {
        Button("Deny", role: .cancel) { onAnswer(.deny) }
            .buttonStyle(.bordered)
    }

    private var alwaysButton: some View {
        Button("Always for this host") { onAnswer(.allowAlways) }
            .buttonStyle(.bordered)
    }

    private var onceButton: some View {
        Button("Allow once") { onAnswer(.allowOnce) }
            .buttonStyle(.borderedProminent)
    }
}

/// One live session in a list: state dot and word, name, last activity, badges.
struct SessionRow: View {
    @ObservedObject var session: SessionModel
    let entry: SessionListEntry?
    let isActive: Bool
    let position: Int

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(session.phase.indicator.color)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("\(position). \(session.displayName)")
                        .font(.headline)
                        .lineLimit(1)
                    if isActive {
                        Text("current")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                    }
                }
                Text(session.endpoint)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if session.profileMissing {
                    // Deleted, or its id changed: the session runs on with what it has.
                    Text("host no longer in config")
                        .font(.caption)
                        .foregroundStyle(Color.warningText)
                }
                // Refreshes the relative time while the list is on screen.
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    Text("\(session.stateLabel) · \(SessionList.relativeTime(since: entry?.lastActivity, now: .now))")
                        .font(.caption)
                        .foregroundStyle(session.phase.indicator == .failed ? Color.errorText : Color.secondary)
                }
            }
            Spacer(minLength: 8)
            if session.hasHeldClipboardRequest {
                Image(systemName: "doc.on.clipboard")
                    .foregroundStyle(Color.warningText)
                    .accessibilityLabel("Wants to copy to the clipboard")
            }
            if entry?.hasUnseenBell == true {
                Image(systemName: "bell.fill")
                    .foregroundStyle(Color.warningText)
                    .accessibilityLabel("Bell")
            } else if entry?.hasUnseenOutput == true {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 9, height: 9)
                    .accessibilityLabel("New output")
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
#endif
