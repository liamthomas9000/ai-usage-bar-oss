import AppKit
import Combine
import CryptoKit
import IOKit

enum AccessoryKind: String {
    case mouse = "Mouse", keyboard = "Keyboard", trackpad = "Trackpad", input = "Keyboard / mouse"
    case phone = "Phone", tablet = "Tablet", headphones = "Headphones", chargingCase = "Charging case"
    case controller = "Controller", hub = "USB hub", storage = "Storage", receiver = "USB receiver", accessory =
        "Accessory"
    var symbol: String {
        switch self {
        case .mouse: return "computermouse"
        case .keyboard, .input: return "keyboard"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .phone: return "iphone"
        case .tablet: return "ipad"
        case .headphones: return "headphones"
        case .chargingCase: return "airpods.chargingcase"
        case .controller: return "gamecontroller"
        case .hub, .receiver: return "cable.connector"
        case .storage: return "externaldrive"
        case .accessory: return "pc"
        }
    }
    static func classify(name: String, hint: String = "", usage: Int? = nil, page: Int? = nil, usbClass: Int? = nil)
        -> AccessoryKind
    {
        let text = (name + " " + hint).lowercased()
        if text.contains("iphone") || hint.lowercased() == "phone" || hint.lowercased() == "smartphone" {
            return .phone
        }
        if text.contains("ipad") || text.contains("tablet") { return .tablet }
        if text.contains("trackpad") || text.contains("touchpad") { return .trackpad }
        if text.contains("mouse") { return .mouse }
        if text.contains("keyboard") { return .keyboard }
        if text.contains("headphone") || text.contains("airpod") || text.contains("headset") || text.contains("beats") {
            return .headphones
        }
        if text.contains("gamepad") || text.contains("controller") { return .controller }
        if page == 1 {
            if usage == 2 { return .mouse }
            if usage == 6 { return .keyboard }
            if usage == 4 || usage == 5 { return .controller }
        }
        if usbClass == 9 || text.contains(" hub") { return .hub }
        if usbClass == 8 { return .storage }
        if text.contains("receiver") { return .receiver }
        return .accessory
    }
}
struct AccessoryCharge: Equatable {
    let label: String
    let percent: Int
    static func percent(_ value: Any?) -> Int? {
        let number: Double?
        if let value = value as? String {
            number = Double(value.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        } else if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            number = value.doubleValue
        } else {
            number = nil
        }
        guard let number, number.isFinite, (0...100).contains(number) else { return nil }
        return Int(number.rounded())
    }
}
struct ConnectedAccessory: Identifiable, Equatable {
    let id: String
    var name: String
    var kind: AccessoryKind
    var transports: Set<String>
    var charges: [AccessoryCharge]
    var subtitle: String { transports.sorted().joined(separator: " + ") + " · " + kind.rawValue }
    // Matching identifiers remain in memory; never show addresses or serials.
    static func identity(_ material: String) -> String {
        SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func address(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        let value = raw.lowercased().filter { $0.isHexDigit }
        return value.count == 12 ? value : nil
    }
    static func hid(_ values: [String: Any], registryID: String, usbParent: String? = nil) -> ConnectedAccessory? {
        guard (values["Connected"] as? Bool) != false, (values["Built-In"] as? Bool) != true,
            (values["HIDVirtualDevice"] as? Bool) != true,
            let name = values["Product"] as? String, !name.isEmpty,
            !name.lowercased().contains("apple internal"), let transport = values["Transport"] as? String
        else { return nil }
        let bluetooth = transport.lowercased().contains("bluetooth")
        guard bluetooth || transport.uppercased() == "USB" else { return nil }
        let address = address(values["DeviceAddress"]) ?? address(values["BluetoothAddress"])
        let physical = values["PhysicalDeviceUniqueID"] as? String
        let material =
            bluetooth
            ? address.map { "bt:" + $0 } ?? "hid:" + (physical ?? registryID)
            : usbParent.map { "usb:" + $0 } ?? "hid:" + (physical ?? registryID)
        let charges =
            AccessoryCharge.percent(values["BatteryPercent"]).map { [AccessoryCharge(label: "Battery", percent: $0)] }
            ?? []
        return ConnectedAccessory(
            id: identity(material), name: name,
            kind: AccessoryKind.classify(
                name: name, usage: (values["PrimaryUsage"] as? NSNumber)?.intValue,
                page: (values["PrimaryUsagePage"] as? NSNumber)?.intValue),
            transports: [bluetooth ? "Bluetooth" : "USB"], charges: charges)
    }
    static func usb(_ values: [String: Any], registryID: String) -> ConnectedAccessory? {
        guard (values["Built-In"] as? Bool) != true, (values["Connected"] as? Bool) != false,
            let name = values["USB Product Name"] as? String, !name.isEmpty,
            !name.lowercased().contains("apple internal")
        else { return nil }
        return ConnectedAccessory(
            id: identity("usb:" + registryID), name: name,
            kind: AccessoryKind.classify(name: name, usbClass: (values["bDeviceClass"] as? NSNumber)?.intValue),
            transports: ["USB"],
            charges: AccessoryCharge.percent(values["BatteryPercent"]).map {
                [AccessoryCharge(label: "Battery", percent: $0)]
            } ?? [])
    }
    static func merge(_ observations: [ConnectedAccessory]) -> [ConnectedAccessory] {
        var devices: [String: ConnectedAccessory] = [:]
        for device in observations {
            guard var old = devices[device.id] else { devices[device.id] = device; continue }
            old.transports.formUnion(device.transports)
            if (old.kind == .mouse && device.kind == .keyboard) || (old.kind == .keyboard && device.kind == .mouse) {
                old.kind = .input
            } else if old.kind == .accessory || old.kind == .receiver {
                old.kind = device.kind
            }
            for charge in device.charges {
                if let index = old.charges.firstIndex(where: { $0.label == charge.label }) {
                    old.charges[index] = charge
                } else {
                    old.charges.append(charge)
                }
            }
            devices[device.id] = old
        }
        return devices.values.sorted {
            $0.name == $1.name ? $0.id < $1.id : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
struct BluetoothAccessories {
    let connected: [ConnectedAccessory]
    let disconnectedIDs: Set<String>
    static func parse(_ data: Data) -> BluetoothAccessories? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let controllers = root["SPBluetoothDataType"] as? [[String: Any]], !controllers.isEmpty
        else { return nil }
        var devices: [ConnectedAccessory] = [], disconnected = Set<String>()
        for controller in controllers {
            for key in ["device_connected", "device_not_connected"] where controller[key] != nil {
                guard controller[key] is [[String: Any]] else { return nil }
            }
            for entry in controller["device_not_connected"] as? [[String: Any]] ?? [] {
                for value in entry.values {
                    if let properties = value as? [String: Any],
                        let address = ConnectedAccessory.address(properties["device_address"])
                    {
                        disconnected.insert(ConnectedAccessory.identity("bt:" + address))
                    }
                }
            }
            for entry in controller["device_connected"] as? [[String: Any]] ?? [] {
                for (name, value) in entry {
                    guard let properties = value as? [String: Any],
                        let address = ConnectedAccessory.address(properties["device_address"]), !name.isEmpty
                    else { continue }
                    var charges: [AccessoryCharge] = []
                    for (key, label) in [
                        ("device_batteryLevelMain", "Battery"), ("device_batteryLevelLeft", "Left"),
                        ("device_batteryLevelRight", "Right"), ("device_batteryLevelCase", "Case"),
                    ] {
                        if let percent = AccessoryCharge.percent(properties[key]) {
                            charges.append(AccessoryCharge(label: label, percent: percent))
                        }
                    }
                    let kind: AccessoryKind =
                        charges.count == 1 && charges.first?.label == "Case"
                        ? .chargingCase
                        : AccessoryKind.classify(name: name, hint: properties["device_minorType"] as? String ?? "")
                    devices.append(
                        ConnectedAccessory(
                            id: ConnectedAccessory.identity("bt:" + address), name: name, kind: kind,
                            transports: ["Bluetooth"], charges: charges))
                }
            }
        }
        return BluetoothAccessories(connected: devices, disconnectedIDs: disconnected)
    }
}
struct ConnectedDevicesReading {
    let devices: [ConnectedAccessory]
    let notices: [String]
    let at: Date
}
enum ConnectedDeviceProbe {
    static func read() -> ConnectedDevicesReading {
        var devices: [ConnectedAccessory] = [], notices: [String] = []
        for cls in ["IOUSBHostDevice", "IOHIDDevice", "AppleDeviceManagementHIDEventService", "IOBluetoothHIDDriver"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iterator) == KERN_SUCCESS
            else { notices.append("Some USB/input devices could not be read."); continue }
            defer { IOObjectRelease(iterator) }
            var entry = IOIteratorNext(iterator)
            while entry != 0 {
                var properties: Unmanaged<CFMutableDictionary>?, registryID: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &registryID)
                if IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                    let values = properties?.takeRetainedValue() as? [String: Any]
                {
                    let device =
                        cls == "IOUSBHostDevice"
                        ? ConnectedAccessory.usb(values, registryID: String(registryID))
                        : ConnectedAccessory.hid(values, registryID: String(registryID), usbParent: usbParent(entry))
                    if let device { devices.append(device) }
                }
                IOObjectRelease(entry); entry = IOIteratorNext(iterator)
            }
        }
        // Import connected devices, not merely paired devices. No discovery,
        // pairing, phone access or settings changes are requested.
        let bluetooth = BatteryController.run(
            "/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json", "-timeout", "6"], timeout: 8
        ).flatMap(BluetoothAccessories.parse)
        if let bluetooth {
            let active = Set(bluetooth.connected.map(\.id))
            devices.removeAll { bluetooth.disconnectedIDs.contains($0.id) && !active.contains($0.id) }
            devices.append(contentsOf: bluetooth.connected)
        } else {
            notices.append("Bluetooth details are unavailable. USB/input devices are still shown.")
        }
        return ConnectedDevicesReading(
            devices: ConnectedAccessory.merge(devices), notices: Array(Set(notices)).sorted(), at: Date())
    }
    private static func usbParent(_ entry: io_registry_entry_t) -> String? {
        var current = entry
        for _ in 0..<16 {
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            if current != entry { IOObjectRelease(current) }
            guard result == KERN_SUCCESS, parent != 0 else { return nil }
            if IOObjectConformsTo(parent, "IOUSBHostDevice") != 0 {
                var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(parent, &id); IOObjectRelease(parent)
                return String(id)
            }
            current = parent
        }
        if current != entry { IOObjectRelease(current) }
        return nil
    }
}
final class ConnectedDevicesController: ObservableObject {
    @Published private(set) var devices: [ConnectedAccessory] = []
    @Published private(set) var notices: [String] = []
    @Published private(set) var readAt: Date?
    @Published private(set) var refreshing = false
    private let read: () -> ConnectedDevicesReading
    private let queue = DispatchQueue(label: "com.aiusagebar.app.devices", qos: .utility)
    private var timer: Timer?
    private var generation = 0
    init(read: @escaping () -> ConnectedDevicesReading = ConnectedDeviceProbe.read) { self.read = read }
    var fresh: Bool {
        guard let readAt else { return false }; let age = Date().timeIntervalSince(readAt); return age >= 0 && age < 45
    }
    deinit { timer?.invalidate() }
    /// Driven by the Connected devices section being on screen (Battery tab
    /// open and the section expanded), since each read spawns system_profiler.
    func setVisible(_ visible: Bool) {
        timer?.invalidate(); timer = nil
        guard visible else {
            generation += 1
            if refreshing { refreshing = false }
            return
        }
        // Re-expanding within one interval reuses the last reading.
        if readAt.map({ abs($0.timeIntervalSinceNow) >= 15 }) ?? true { refresh() }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 1.5
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    func refresh() {
        guard !refreshing else { return }; refreshing = true
        queue.async { [weak self, generation] in
            guard let reading = self?.read() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.devices = reading.devices; self.notices = reading.notices
                self.readAt = reading.at; self.refreshing = false
            }
        }
    }
}
