import Foundation
import Combine
import CryptoKit
import UserNotifications

// MARK: - The app's own (local) notifications
//
// No server involved. One kind on iOS:
//
//  • Project reminder: about a day after leaving the editor on a project that was changed and not exported since, one nudge
//    to finish it ("Your edit is waiting"), in the daytime. Coming back to the editor cancels it, exporting that project
//    cancels it, and it is never repeated - a reminder the user ignores is not followed by another.
//
// (Android also says "your video is ready" when an export finishes in the background. iOS stops an export when the app is
// backgrounded - GPU work isn't allowed there - so there is nothing to announce.)
//
// Tapping the reminder opens that project: the tap lands here (UNUserNotificationCenterDelegate) and HomeView picks the
// project up from `pendingProjectPath`, the same way it picks up an incoming ZIP from IncomingFileCenter.
// Permission is asked after the first finished export, when a notification is obviously useful - not at the first launch.

final class AppNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()

    /// Settings switch (on by default).
    static let remindersKey = "notify_project_reminders"
    private static let permissionAskedKey = "notify_permission_asked"
    private static let reminderProjectKey = "notify_reminder_project"
    private static let exportedTimelineKey = "notify_exported_timeline:"   // + project path -> SHA-256 of its timeline at export
    private static let reminderID = "project-reminder"
    private static let projectPathInfo = "projectPath"

    /// A day later, moved into 10:00 - 20:00 local time.
    private static let reminderDelay: TimeInterval = 24 * 60 * 60
    private static let dayStartHour = 10, dayEndHour = 20

    /// The project a tapped reminder asks to open; HomeView takes it with `takePendingProject()`.
    @Published private(set) var pendingProjectPath: String?

    private let defaults = UserDefaults.standard
    private var center: UNUserNotificationCenter { .current() }
    /// Taking a reminder back waits for an answer from the system's notification service. On the main thread a slow service
    /// froze the editor while it opened, so it happens here, one call after another (a new reminder is never taken back by an older call).
    private let serviceQueue = DispatchQueue(label: "doubleclips.notifications", qos: .utility)

    private override init() { super.init() }

    /// Call once at launch: the delegate must be set before a tap that launched the app is delivered.
    func activate() {
        center.delegate = self
    }

    /// Asks HomeView to open this project in the editor (a filled template that became a project).
    func requestOpenProject(_ path: String) { pendingProjectPath = path; projectOpened.send() }
    /// A project is about to open: a page that lies over the app (a linked template) makes room.
    let projectOpened = PassthroughSubject<Void, Never>()

    func takePendingProject() -> String? {
        defer { pendingProjectPath = nil }
        return pendingProjectPath
    }

    // MARK: Permission

    /// Asks for permission once, after the first finished export.
    /// `then` runs on the main thread once the question is answered, or right away when it isn't asked.
    func askPermissionOnce(then: @escaping () -> Void = {}) {
        let done = { DispatchQueue.main.async(execute: then) }
        guard !defaults.bool(forKey: Self.permissionAskedKey) else { return done() }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return done() }
            self.defaults.set(true, forKey: Self.permissionAskedKey)
            self.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in done() }
        }
    }

    // MARK: Export

    /// An export of this project finished: no reminder for it until its timeline changes again.
    func exportFinished(projectPath: String) {
        if let digest = Self.timelineDigest(projectPath) {
            defaults.set(digest, forKey: Self.exportedTimelineKey + projectPath)
        }
        if defaults.string(forKey: Self.reminderProjectKey) == projectPath { cancelProjectReminder() }
    }

    // MARK: Reminder

    /// The editor was left on this project. Replaces a reminder waiting for another project (only the latest one is worth it).
    func scheduleProjectReminder(project: ProjectData) {
        guard defaults.object(forKey: Self.remindersKey) as? Bool ?? true else {
            cancelProjectReminder()
            return
        }
        guard !exportedSinceLastChange(project.projectPath) else { return }
        let fireDate = Self.reminderTime(from: Date())
        let title = project.projectTitle.isEmpty ? URL(fileURLWithPath: project.projectPath).lastPathComponent : project.projectTitle

        serviceQueue.async { self.center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: break
            default: return   // not allowed: nothing would be shown anyway
            }
            // Three phrasings, picked by the day it fires, so it doesn't read the same every time.
            let variant = (Calendar.current.ordinality(of: .day, in: .year, for: fireDate) ?? 0) % 3
            let titles = ["Your edit is waiting", "Almost there?", "Ready to finish it?"]
            let bodies = ["Pick up \"%@\" where you left off.", "\"%@\" is one export away from done.", "Jump back into \"%@\"."]
            let content = UNMutableNotificationContent()
            content.title = L(titles[variant])
            content.body = Lf(bodies[variant], title)
            content.sound = .default
            content.userInfo = [Self.projectPathInfo: project.projectPath]

            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let request = UNNotificationRequest(identifier: Self.reminderID, content: content,
                                                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
            // Same identifier: this replaces the one waiting, if any.
            self.center.add(request) { error in
                if error == nil { self.defaults.set(project.projectPath, forKey: Self.reminderProjectKey) }
            }
        } }
    }

    /// The user is back in the editor (or turned reminders off): the waiting reminder goes.
    func cancelProjectReminder() {
        serviceQueue.async { self.center.removePendingNotificationRequests(withIdentifiers: [Self.reminderID]) }
        defaults.removeObject(forKey: Self.reminderProjectKey)
    }

    /// About a day later, moved into the daytime window (past 20:00 -> 19:00, before 10:00 -> 10:00).
    static func reminderTime(from now: Date) -> Date {
        let calendar = Calendar.current
        let target = now.addingTimeInterval(reminderDelay)
        let hour = calendar.component(.hour, from: target)
        if hour < dayStartHour {
            return calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: target) ?? target
        }
        if hour >= dayEndHour {
            return calendar.date(bySettingHour: dayEndHour - 1, minute: 0, second: 0, of: target) ?? target
        }
        return target
    }

    /// The timeline is exactly what was last exported. Compared by content, not by date: the editor saves the timeline when
    /// it is left, changed or not.
    private func exportedSinceLastChange(_ projectPath: String) -> Bool {
        guard let exported = defaults.string(forKey: Self.exportedTimelineKey + projectPath),
              let current = Self.timelineDigest(projectPath) else { return false }
        return exported == current
    }

    private static func timelineDigest(_ projectPath: String) -> String? {
        let url = URL(fileURLWithPath: IOHelper.combinePath(projectPath, Constants.DEFAULT_TIMELINE_FILENAME))
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: UNUserNotificationCenterDelegate

    /// A reminder tapped: HomeView opens its project.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo[Self.projectPathInfo] as? String {
            DispatchQueue.main.async { self.pendingProjectPath = path }
        }
        completionHandler()
    }

    /// The app is open: a reminder to come back to it would be noise.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
