import Foundation
protocol ObservableObject {}
protocol CBCentralManagerDelegate {}
protocol CBPeripheralDelegate {}
@propertyWrapper struct Published<T> { var wrappedValue: T }
enum Permission { case write, writeWithoutResponse }
enum Mode { case withResponse, withoutResponse }
typealias CBUUID = String
let CBAdvertisementDataLocalNameKey = "name"
enum State { case poweredOn, poweredOff, unauthorized, disconnected, connecting, connected }
class CBCentralManager {
    static var instance: CBCentralManager!
    var state = State.poweredOn
    var cache: [CBPeripheral] = []
    var attempts: [UUID] = []
    init(delegate: CBCentralManagerDelegate, queue: DispatchQueue) { Self.instance = self }
    func connect(_ p: CBPeripheral) { attempts.append(p.identifier); p.state = .connecting }
    func cancelPeripheralConnection(_ p: CBPeripheral) { p.state = .disconnected }
    func retrievePeripherals(withIdentifiers ids:[UUID]) -> [CBPeripheral] {cache.filter{ids.contains($0.identifier)}}
    var isScanning = false
    var scans = 0
    var system: [CBPeripheral] = []
    func retrieveConnectedPeripherals(withServices services: [String]) -> [CBPeripheral] { system }
    func stopScan() { isScanning = false }
    func scanForPeripherals(withServices: [String]?) { isScanning = true; scans += 1 }
}
class CBPeripheral: NSObject {
    let identifier = UUID()
    var state = State.disconnected
    var name: String? = "OA20"
    var delegate: CBPeripheralDelegate?
    var services: [CBService]? = []
    var canSendWriteWithoutResponse = true
    var sent: [[UInt8]] = []
    func writeValue(_ data: Data, for c: CBCharacteristic, type: Mode) { sent.append(Array(data)) }
    func discoverServices(_ s: [String]?) {}
    func discoverCharacteristics(_ c: [String]?, for service: CBService) {}
}
class CBCharacteristic {var properties:Set<Permission> = [.write]; var uuid = "FFF3"}
class CBService {var uuid = "FFF0"; var characteristics: [CBCharacteristic]? = []}
extension String {init(string: String){ self = string }}
class Timer {
    static var active: [Timer] = []
    static var now = 0.0
    var repeats = false
    var valid = true
    var delay: Double
    var run: (Timer)->Void
    init(_ delay: Double, _ run: @escaping (Timer)->Void) { self.delay=delay; self.run=run }
    static func scheduledTimer(withTimeInterval t: Double, repeats: Bool, block: @escaping(Timer)->Void) -> Timer {
        let v = Timer(t,block)
        v.repeats = repeats
        active.append(v)
        return v
    }
    func invalidate(){valid=false}
    static func tick(_ delay: Double){
        guard let t=active.first(where: {$0.valid && $0.delay == delay}) else {fatalError("No timer \(delay)")}
        if !t.repeats { t.invalidate() }
        now += delay
        t.run(t)
    }
}
class RunLoop {
    static let main = RunLoop()
    enum Mode { case common }
    func add(_ timer:Timer, forMode mode:Mode){}
}

// No access to preferences on the user's Mac.
final class UserDefaults {
    static let standard = UserDefaults()
    private var values: [String:[String]] = [:]
    func stringArray(forKey key: String) -> [String]? { values[key] }
    func set(_ value: [String], forKey key: String) { values[key] = value }
}
