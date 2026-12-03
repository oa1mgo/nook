//
//  NotchActivityCoordinator.swift
//  Nook
//
//  Coordinates live activities and expanding views for the notch
//

import Combine
import SwiftUI

// MARK: - Activity Types

/// Types of activities that can be shown in the notch
enum NotchActivityType: Equatable {
    case claude      // Claude is processing
    case codex       // Codex is processing
    case opencode    // OpenCode is processing
    case cursor      // Cursor is processing
    case antigravity // Antigravity is processing
    case none
}

// MARK: - Expanding Activity

/// An activity that expands the notch to the sides
struct ExpandingActivity: Equatable {
    var show: Bool = false
    var type: NotchActivityType = .none
    var value: CGFloat = 0

    static let empty = ExpandingActivity()
}

// MARK: - Peek Notification

/// Types of peek notifications
enum PeekNotificationType: Equatable {
    case agentStatus    // Show AI agent status
    case musicStatus    // Show music status
}

/// A temporary notification shown at the bottom of the notch
struct PeekNotification: Equatable {
    var show: Bool = false
    var type: PeekNotificationType = .agentStatus
    var message: String = ""
    var icon: String = "checkmark.circle.fill"
    var persistent: Bool = false

    static let empty = PeekNotification()
}

// MARK: - Coordinator

/// Coordinates notch activities and state
@MainActor
class NotchActivityCoordinator: ObservableObject {
    static let shared = NotchActivityCoordinator()

    // MARK: - Published State

    /// Current expanding activity (expands notch to sides)
    @Published var expandingActivity: ExpandingActivity = .empty {
        didSet {
            if expandingActivity.show {
                scheduleActivityHide()
            } else {
                activityTask?.cancel()
            }
        }
    }

    /// Peek notification shown at the bottom of the notch (e.g., agent completion, music peek)
    @Published var peekNotification: PeekNotification = .empty {
        didSet {
            if peekNotification.show {
                schedulePeekHide()
            } else {
                peekTask?.cancel()
            }
        }
    }

    /// Duration before auto-hiding the activity
    var activityDuration: TimeInterval = 0 // 0 = manual control (won't auto-hide)

    // MARK: - Private

    private var activityTask: Task<Void, Never>?
    private var peekTask: Task<Void, Never>?

    private init() {}

    // MARK: - Expanding Activity API

    /// Show an expanding activity
    func showActivity(
        type: NotchActivityType,
        value: CGFloat = 0,
        duration: TimeInterval = 0
    ) {
        activityDuration = duration

        withAnimation(.smooth) {
            expandingActivity = ExpandingActivity(
                show: true,
                type: type,
                value: value
            )
        }
    }

    /// Hide the current activity
    func hideActivity() {
        withAnimation(.smooth) {
            expandingActivity = .empty
        }
    }

    /// Toggle activity visibility
    func toggleActivity(type: NotchActivityType, value: CGFloat = 0) {
        if expandingActivity.show && expandingActivity.type == type {
            hideActivity()
        } else {
            showActivity(type: type, value: value)
        }
    }

    // MARK: - Peek Notification API

    /// Show a peek notification
    func showPeek(
        type: PeekNotificationType,
        message: String = "",
        icon: String = "checkmark.circle.fill",
        duration: TimeInterval = 3.0,
        persistent: Bool = false
    ) {
        withAnimation(.smooth) {
            peekNotification = PeekNotification(
                show: true,
                type: type,
                message: message,
                icon: icon,
                persistent: persistent
            )
        }
    }

    /// Show agent status peek notification (e.g., agent running)
    func showAgentStatusPeek(message: String = "Agent", duration: TimeInterval = 3.0) {
        showPeek(type: .agentStatus, message: message, icon: "cpu", duration: duration)
    }

    /// Show music status peek notification
    func showMusicStatusPeek(message: String = "", duration: TimeInterval = 2.0) {
        let displayMessage = message.isEmpty ? "Music" : message
        showPeek(type: .musicStatus, message: displayMessage, icon: "music.note", duration: duration)
    }

    /// Hide the peek notification
    func hidePeek() {
        withAnimation(.smooth) {
            peekNotification = .empty
        }
    }

    /// Toggle peek notification (show opposite of current state)
    func togglePeek() {
        if peekNotification.show {
            hidePeek()
        } else {
            // Toggle to the opposite type based on what's currently running
            if isAnyProcessing {
                showMusicStatusPeek()
            } else {
                showAgentStatusPeek()
            }
        }
    }

    /// Check if any agent is processing
    private var isAnyProcessing: Bool {
        // This would need to be connected to the session monitor
        // For now, return false and let the caller decide
        false
    }

    // MARK: - Private

    private func scheduleActivityHide() {
        activityTask?.cancel()

        // Duration of 0 means manual control - don't auto-hide
        guard activityDuration > 0 else { return }

        let currentType = expandingActivity.type
        activityTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.activityDuration ?? 3))
            guard let self = self, !Task.isCancelled else { return }

            // Only hide if still showing the same type
            if self.expandingActivity.type == currentType {
                self.hideActivity()
            }
        }
    }

    private func schedulePeekHide() {
        peekTask?.cancel()

        // Persistent notifications don't auto-hide
        if peekNotification.persistent { return }

        let currentType = peekNotification.type
        peekTask = Task { [weak self] in
            // Default duration is 3 seconds
            try? await Task.sleep(for: .seconds(3))
            guard let self = self, !Task.isCancelled else { return }

            // Only hide if still showing the same type
            if self.peekNotification.type == currentType && self.peekNotification.show {
                self.hidePeek()
            }
        }
    }
}
