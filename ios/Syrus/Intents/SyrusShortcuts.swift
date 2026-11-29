import AppIntents

struct SyrusShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenApprovalsIntent(),
            phrases: ["Open approvals in \(.applicationName)", "Show my \(.applicationName) approvals"],
            shortTitle: "Approvals",
            systemImageName: "checkmark.circle"
        )
        AppShortcut(
            intent: OpenRunningJobsIntent(),
            phrases: ["Open running Jobs in \(.applicationName)", "Show running \(.applicationName) Jobs"],
            shortTitle: "Running Jobs",
            systemImageName: "bolt.circle"
        )
        AppShortcut(
            intent: OpenRepositoryHealthIntent(),
            phrases: ["Open repository health in \(.applicationName)", "Show \(.applicationName) repository health"],
            shortTitle: "Repository Health",
            systemImageName: "heart.text.square"
        )
        AppShortcut(
            intent: OpenJobIntent(),
            phrases: ["Open a Job in \(.applicationName)", "Show a Job in \(.applicationName)"],
            shortTitle: "Open Job",
            systemImageName: "number.square"
        )
        AppShortcut(
            intent: OpenNewChatIntent(),
            phrases: ["Start a new chat in \(.applicationName)", "Open a new \(.applicationName) chat"],
            shortTitle: "New Chat",
            systemImageName: "message"
        )
    }

    static var shortcutTileColor: ShortcutTileColor { .navy }
}
