import EvaCore
import EvaDesktop
import Testing
@testable import EvaAgent

private func catalog(_ names: [String], _ preference: LaunchPreference) -> AppCatalog {
    let apps = AppCatalog(apps: names.map {
        InstalledApp(name: $0, launchTarget: "/Applications/\($0).app", source: "test")
    })
    apps.launchPreference = preference
    return apps
}

private func opened(_ goal: String, _ apps: AppCatalog, isFinal: Bool = true) -> String? {
    guard let action = Local.launch(goal, isFinal: isFinal, apps) else { return nil }
    switch action.tool {
    case "open_app": return "app:\(action.args["app"]?.stringValue ?? "")"
    case "open_url": return "web:\(action.args["url"]?.stringValue ?? "")"
    case "switch_tab": return "web:\(action.args["fallback_url"]?.stringValue ?? "")"
    default: return action.tool
    }
}

@Suite struct LaunchPreferenceTests {
    private let installed = ["WhatsApp", "Notion", "YouTube Music", "Xcode"]

    @Test func theSettingOffKeepsTheWebsiteAsBefore() {
        let apps = catalog(installed, LaunchPreference())
        #expect(opened("open whatsapp", apps) == "web:https://web.whatsapp.com/")
        #expect(opened("WhatsApp.", apps) == "web:https://web.whatsapp.com/")
    }

    @Test func theInstalledAppWinsWhenDesktopAppsArePreferred() {
        let apps = catalog(installed, LaunchPreference(desktopFirst: true))
        #expect(opened("open whatsapp", apps) == "app:WhatsApp")
        #expect(opened("Open Whats App.", apps) == "app:WhatsApp")
        #expect(opened("WhatsApp.", apps) == "app:WhatsApp")
        #expect(opened("open notion", apps) == "app:Notion")
    }

    @Test func sayingBrowserKeepsTheWebsite() {
        let apps = catalog(installed, LaunchPreference(desktopFirst: true))
        for goal in ["open whatsapp in the browser", "open whatsapp in browser", "open whatsapp on my browser"] {
            #expect(opened(goal, apps) == "web:https://web.whatsapp.com/", "\(goal)")
        }
    }

    @Test func aSiteWithNoInstalledAppStillOpensTheSite() {
        let apps = catalog(installed, LaunchPreference(desktopFirst: true))
        // "YouTube Music" is another app, and "Xcode" is not the site "x".
        #expect(opened("open youtube", apps) == "web:https://www.youtube.com/")
        #expect(opened("open twitter", apps) == "web:https://x.com/")
        #expect(opened("open gmail", apps) == "web:https://mail.google.com/")
    }

    @Test func aPreferenceForOneNameOverridesTheSetting() {
        let web = catalog(installed, LaunchPreference(desktopFirst: true, byName: ["WhatsApp": "web"]))
        #expect(opened("open whatsapp", web) == "web:https://web.whatsapp.com/")
        #expect(opened("open notion", web) == "app:Notion")

        let app = catalog(installed, LaunchPreference(desktopFirst: false, byName: ["whats app": "app"]))
        #expect(opened("open whatsapp", app) == "app:WhatsApp")
        #expect(opened("open notion", app)?.hasPrefix("web:") == true)
    }
}
