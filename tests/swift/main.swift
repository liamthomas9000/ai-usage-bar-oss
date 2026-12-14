import Foundation

precondition(MenubarConfig().items.isEmpty)
precondition(MenubarConfig([:]).invalid)
precondition(Report.parse(Data(#"{"accounts":[]}"#.utf8))?.accounts.isEmpty == true)
precondition(MenubarConfig.parseItems([["id": "test", "enabled": false]]).isEmpty)
let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: temp) }
let path = temp.appendingPathComponent("config.json")
let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let ready = DispatchSemaphore(value: 0)
MenubarConfig.io.async {
    let settings = MenubarConfig.loadOrCreate(at: path, resources: resources)
    precondition(settings != nil && MenubarConfig(settings!).items.isEmpty)
    ready.signal()
}
precondition(ready.wait(timeout: .now() + 5) == .success)
for (file, mode) in [(temp, 0o700), (path, 0o600), (temp.appendingPathComponent("config.example.json"), 0o600)] {
    let info = try FileManager.default.attributesOfItem(atPath: file.path)
    precondition((info[.posixPermissions] as? NSNumber)?.intValue == mode)
}
print("Private first-run settings verified")
// Run the actual Swift process bridge with a synthetic provider and isolated home.
let folder = temp.appendingPathComponent(".config/aiusagebar")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let synthetic = #"{"accounts":[{"id":"demo","provider":"claude","source":"snapshot","path":"~/input.json"}]}"#
try Data(synthetic.utf8).write(to: folder.appendingPathComponent("config.json"))
let stamp = Int(Date().timeIntervalSince1970)
let sample = """
    {"observed_at":\(stamp),"windows":[{"type":"weekly","used_percent":20,"resets_at":\(stamp+300000)}]}
    """
try Data(sample.utf8).write(to: temp.appendingPathComponent("input.json"))
let finished = DispatchSemaphore(value: 0)
CLIRunner.run(python: "/usr/bin/python3", force: true, home: temp, resources: resources.appendingPathComponent("src")) {
    guard case .success(let data) = $0, let report = Report.parse(data) else { fatalError("Tracker failed") }
    precondition(UsagePresentation.menuText(window: report.accounts.first?.window("weekly")) == "80%")
    finished.signal()
}
precondition(finished.wait(timeout: .now() + 10) == .success)
print("Swift to Python usage reading verified")
BatteryBadgeTests.main()
try ClipboardPerformanceTests.main()
try ClipboardStartupTests.main()
try ConnectedDevicesTests.main()
HealthAlertPolicyTests.main()
HealthEpisodePersistenceTests.main()
try SoundTests.main()
SystemDashboardPresentationTests.main()
try TailscaleTests.main()
UsagePaceTests.main()
