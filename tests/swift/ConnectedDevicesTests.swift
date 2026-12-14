import AppKit
import Foundation

struct ConnectedDevicesTests {
    static var count = 0
    static func check(_ value: @autoclosure () -> Bool, _ name: String) { count += 1; if !value() { fatalError(name) } }
    static func wait(_ controller: ConnectedDevicesController) {
        let deadline = Date().addingTimeInterval(4)
        while controller.refreshing && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(!controller.refreshing, "Device refresh finishes")
    }
    static func main() throws {
        let mouse: [String: Any] = [
            "Product": "Travel Mouse", "Transport": "Bluetooth Low Energy", "PrimaryUsagePage": 1, "PrimaryUsage": 2,
            "DeviceAddress": "11:22:33:44:55:66",
        ]
        let hid = ConnectedAccessory.hid(mouse, registryID: "10")!
        check(hid.kind == .mouse && hid.charges.isEmpty, "Mouse is present without battery")
        check(hid.transports == ["Bluetooth"], "BLE connection labelled")
        check(hid.id.count == 64 && !hid.id.contains("11:22"), "No raw address in UI identity")
        check(
            ConnectedAccessory.hid(mouse.merging(["Connected": false]) { _, b in b }, registryID: "10") == nil,
            "Disconnected HID excluded")
        check(
            ConnectedAccessory.hid(mouse.merging(["Built-In": true]) { _, b in b }, registryID: "10") == nil,
            "Built-in HID excluded")
        check(
            ConnectedAccessory.hid(mouse.merging(["HIDVirtualDevice": true]) { _, b in b }, registryID: "10") == nil,
            "Virtual HID excluded")
        let unknown: [String: Any] = [
            "Product": "Model X", "Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 6,
        ]
        check(ConnectedAccessory.hid(unknown, registryID: "20")?.kind == .keyboard, "Keyboard usage class")
        let phone = ConnectedAccessory.usb(["USB Product Name": "iPhone", "bDeviceClass": 0], registryID: "30")!
        check(
            phone.kind == .phone && phone.charges.isEmpty && phone.transports == ["USB"],
            "USB phone visible without trust or battery")
        check(
            ConnectedAccessory.usb(["USB Product Name": "Internal", "Built-In": true], registryID: "31") == nil,
            "Internal USB excluded")
        check(AccessoryKind.classify(name: "Headphones") == .headphones, "Headphones are not mistaken for a phone")
        check(AccessoryKind.classify(name: "USB hub", usbClass: 9) == .hub, "Hub classification")
        check(AccessoryKind.classify(name: "Drive", usbClass: 8) == .storage, "Storage classification")
        for (value, expected) in [("0%", 0), ("100%", 100), (" 63% ", 63)] {
            check(AccessoryCharge.percent(value) == expected, "Actual battery fraction")
        }
        for bad: Any in [-1, 101, Double.nan, Double.infinity, "unknown", true] {
            check(AccessoryCharge.percent(bad) == nil, "Invalid battery never invented")
        }
        let report: [String: Any] = [
            "SPBluetoothDataType": [
                [
                    "device_connected": [
                        ["Travel Mouse": ["device_address": "11-22-33-44-55-66", "device_minorType": "Mouse"]],
                        [
                            "Headphones": [
                                "device_address": "AA:22:33:44:55:66", "device_batteryLevelLeft": "100%",
                                "device_batteryLevelRight": "87%", "device_batteryLevelCase": "0%",
                            ]
                        ],
                        ["Headphones": ["device_address": "BB:22:33:44:55:66", "device_batteryLevelCase": "45%"]],
                    ],
                    "device_not_connected": [
                        ["Old Keyboard": ["device_address": "CC:22:33:44:55:66", "device_batteryLevelMain": "50%"]]
                    ],
                ]
            ]
        ]
        let bluetooth = BluetoothAccessories.parse(try JSONSerialization.data(withJSONObject: report))!
        check(bluetooth.connected.count == 3, "Only currently connected Bluetooth devices")
        check(
            bluetooth.connected.first(where: { $0.kind == .headphones })?.charges.count == 3,
            "Earbud and case levels separate")
        check(
            bluetooth.connected.first(where: { $0.kind == .chargingCase })?.charges.first?.percent == 45,
            "Separate case connection identified")
        let merged = ConnectedAccessory.merge([hid, phone] + bluetooth.connected)
        check(
            merged.count == 4 && merged.filter { $0.kind == .mouse }.count == 1,
            "Same mouse from HID and Bluetooth deduplicates")
        check(merged.filter { $0.name == "Headphones" }.count == 2, "Distinct addresses not collapsed by equal names")
        check(BluetoothAccessories.parse(Data("bad".utf8)) == nil, "Invalid Bluetooth source unavailable")
        check(
            BluetoothAccessories.parse(Data(#"{"SPBluetoothDataType":[{"controller_properties":{}}]}"#.utf8))?.connected
                .isEmpty == true, "Empty connected list supported")
        let usb = ConnectedAccessory.usb(["USB Product Name": "Receiver"], registryID: "40")!
        let keyboard = ConnectedAccessory.hid(unknown, registryID: "41", usbParent: "40")!
        check(
            ConnectedAccessory.merge([usb, keyboard]).count == 1 && keyboard.id == usb.id,
            "USB HID merges by physical parent")
        var earlier = hid; earlier.charges = [AccessoryCharge(label: "Battery", percent: 70)]
        var later = hid; later.charges = [AccessoryCharge(label: "Battery", percent: 65)]
        check(
            ConnectedAccessory.merge([earlier, later])[0].charges[0].percent == 65, "Later observation updates battery")
        check(
            BluetoothAccessories.parse(Data(#"{"SPBluetoothDataType":[{"device_connected":"bad"}]}"#.utf8)) == nil,
            "Malformed connection list is not a confirmed empty list")
        var next = merged
        let controller = ConnectedDevicesController(read: {
            ConnectedDevicesReading(devices: next, notices: [], at: Date())
        })
        controller.refresh(); wait(controller)
        check(controller.devices.count == 4, "Async controller publishes result")
        next = [phone]; controller.refresh(); wait(controller)
        check(controller.devices == [phone], "Removed accessories disappear, no old battery retained")
        let stale = ConnectedDevicesController(read: {
            ConnectedDevicesReading(devices: [phone], notices: [], at: Date().addingTimeInterval(-100))
        })
        stale.refresh(); wait(stale); check(!stale.fresh, "Old devices are last-seen, not current")
        next = []
        controller.refresh()
        controller.setVisible(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(!controller.refreshing && controller.devices == [phone], "Closed section ignores its last callback")
        print("\(count) connected-device checks passed")
    }
}
