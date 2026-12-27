import SwiftUI
import CoreBluetooth

@main
struct LumaApp: App {
    var body: some Scene { WindowGroup { Panel() } }
}

final class Lights: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    @Published var devices = [CBPeripheral]()
    @Published var status = [UUID:String]()
    @Published var ports = [UUID:CBCharacteristic]()
    @Published var notice = "Подготовка Bluetooth…"
    @Published private(set) var scanning = false
    @Published private(set) var bluetoothReady = false
    @Published private var hasSearched = false
    private(set) var busy = false
    @Published var log = [String]()
    private var foreground = true
    private var searchRefresh: Timer?
    private var checks = [UUID:Timer]()
    private var incompatible = Set<UUID>()
    private var targets = [CBPeripheral]()
    private var packets = [Frame]()
    private var pending = Set<UUID>()
    private var deadline: Timer?
    private var failed = false

    private let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }
    func record(_ message: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        log = ["\(stamp)  \(message)"] + Array(log.prefix(4))
    }

    // A tap pauses the lamp only until the next manual search.
    private var paused = Set<UUID>()
    private static let groupKey = "lights.oa20.group.v1"
    @Published private var saved = Set((UserDefaults.standard.stringArray(forKey: Lights.groupKey) ?? [])
        .compactMap { UUID(uuidString: $0) }) {
        didSet {
            UserDefaults.standard.set(saved.map { $0.uuidString }.sorted(), forKey: Lights.groupKey)
        }
    }
    @Published private var selected = Set<UUID>()
    private var retries = [UUID:Timer]()
    private var attempts = [UUID:Int]()
    private static let discoveryLimit = 3

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothReady = central.state == .poweredOn
        if bluetoothReady {
            updateNotice()
            return
        }
        stopEffect()
        hasSearched = false
        searchRefresh?.invalidate()
        for check in checks.values { check.invalidate() }
        checks.removeAll()
        incompatible.removeAll()
        for retry in retries.values { retry.invalidate() }
        retries.removeAll()
        selected.removeAll()
        commands.removeAll()
        liveQueue.removeAll()
        scanning = false
        devices.removeAll()
        ports.removeAll()
        status.removeAll()
        if busy { finish(false) }
        progress = ""
        notice = central.state == .unauthorized ? "Разрешите Bluetooth для Luma в Настройках" : "Bluetooth недоступен"
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active {
            // Recover existing connections only. Discovery always requires a tap.
            guard bluetoothReady else { return }
            for p in devices where selected.contains(p.identifier) { connect(p) }
            updateNotice()
        } else {
            stopEffect()
            liveQueue.removeAll()
            commands.removeAll { $0.action != .off }
            // Never resume an unsent power-on or color after suspension.
            if busy && currentAction != .off && !packets.isEmpty {
                packets.removeAll()
                failed = true
                if pending.isEmpty { finish(false) }
            }
            if scanning { stopSearch() }
        }
    }

    private func updateNotice() {
        if !ports.isEmpty { notice = "Нажатие на лампу отключит её до следующего поиска." }
        else if !selected.isEmpty { notice = "Подключаю лампы… Нажмите на лампу для отмены." }
        else if !devices.isEmpty { notice = "Нажмите на отключённую лампу для повторного подключения." }
        else if scanning { notice = "Ищу лампы OA20 рядом…" }
        else { notice = "Нажмите «Поиск», чтобы найти лампы OA20." }
    }

    func scan() {
        guard central.state == .poweredOn else { return }
        if scanning { stopSearch() } else { startSearch() }
    }

    private func stopSearch() {
        searchRefresh?.invalidate()
        if central.state == .poweredOn { central.stopScan() }
        scanning = false
        updateNotice()
    }

    private func startSearch() {
        guard foreground, central.state == .poweredOn else { return }
        hasSearched = true
        let missing = saved.subtracting(devices.map { $0.identifier })
        if !missing.isEmpty {
            devices.append(contentsOf: central.retrievePeripherals(withIdentifiers: Array(missing)))
        }
        paused.removeAll()
        attempts.removeAll()
        incompatible.removeAll()
        devices.removeAll { $0.state == .disconnected && !saved.contains($0.identifier) && !selected.contains($0.identifier) }
        scanning = true
        refreshSearch()
    }

    private func refreshSearch() {
        guard foreground, scanning, central.state == .poweredOn else { return }
        searchRefresh?.invalidate()
        // A fresh scan lets iOS deliver previously coalesced advertisements again.
        central.stopScan()
        central.scanForPeripherals(withServices: nil)
        for p in devices { connect(p) }
        // Lamps already connected to iOS may no longer advertise.
        for p in central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "FFF0")]) {
            consider(p, advertisedName: nil)
        }
        updateNotice()
        searchRefresh = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
            guard let self, self.foreground, self.scanning, !self.busy else { return }
            if !self.ready || !self.central.isScanning { self.refreshSearch() }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String:Any], rssi RSSI: NSNumber) {
        consider(p, advertisedName: advertisementData[CBAdvertisementDataLocalNameKey] as? String)
    }

    private func consider(_ p: CBPeripheral, advertisedName: String?) {
        let id = p.identifier
        let names = [advertisedName, p.name]
        let matches = names.compactMap { $0 }.contains { name in
            let key = name.uppercased().filter { $0.isLetter || $0.isNumber }
            return key.contains("OA20")
        }
        guard scanning, saved.contains(id) || matches else { return }
        if let index = devices.firstIndex(where: { $0.identifier == id }) {
            if devices[index] !== p {
                // A fresh object can replace an idle reference returned from the iOS cache.
                guard devices[index].state == .disconnected, ports[id] == nil else { return }
                clearTimers(id)
                devices[index] = p
            }
        } else {
            devices.append(p)
        }
        if paused.contains(id) || incompatible.contains(id) {
            status[id] = paused.contains(id) ? "Пауза • нажмите для подключения" : "Нет канала FFF3"
            updateNotice()
            return
        }
        connect(p)
    }

    private func clearTimers(_ id: UUID) {
        checks.removeValue(forKey: id)?.invalidate()
        retries.removeValue(forKey: id)?.invalidate()
    }

    private func connect(_ p: CBPeripheral) {
        let id = p.identifier
        guard foreground, central.state == .poweredOn, !paused.contains(id),
              !incompatible.contains(id), ports[id] == nil, checks[id] == nil,
              retries[id] == nil else { return }
        if !saved.contains(id) {
            guard attempts[id, default: 0] < Self.discoveryLimit else { return }
            attempts[id, default: 0] += 1
        }
        if !busy { progress = "" }
        if !group.contains(id) { stopEffect() }
        selected.insert(id)
        p.delegate = self
        status[id] = "Автоподключение…"
        if p.state == .connected {
            inspect(p)
        } else {
            checkTimeout(p)
            if p.state == .disconnected { central.connect(p) }
        }
        updateNotice()
    }

    func toggle(_ p: CBPeripheral) {
        stopEffect()
        let id = p.identifier
        if !selected.contains(id) && !saved.contains(id) {
            paused.remove(id)
            attempts[id] = nil
            incompatible.remove(id)
            connect(p)
            return
        }
        paused.insert(id)
        clearTimers(id)
        progress = ""
        selected.remove(id)
        saved.remove(id)
        ports[id] = nil
        status[id] = "Пауза • нажмите для подключения"
        if p.state != .disconnected { central.cancelPeripheralConnection(p) }
        updateNotice()
    }

    private func wantsConnection(_ p: CBPeripheral) -> Bool {
        central.state == .poweredOn && selected.contains(p.identifier) && devices.contains { $0 === p }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard wantsConnection(p) else {
            if central.state == .poweredOn { central.cancelPeripheralConnection(p) }
            return
        }
        inspect(p)
    }

    private func inspect(_ p: CBPeripheral) {
        guard ports[p.identifier] == nil else { return }
        status[p.identifier] = "Проверка…"
        checkTimeout(p)
        p.discoverServices([CBUUID(string: "FFF0")])
    }

    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard wantsConnection(p), p.state == .connected, ports[p.identifier] != nil,
              invalidatedServices.contains(where: { $0.uuid == CBUUID(string: "FFF0") }) else { return }
        dropChannel(p)
        record("Повторная проверка • " + String(p.identifier.uuidString.suffix(4)))
        inspect(p)
        updateNotice()
    }

    private func dropChannel(_ p: CBPeripheral) {
        let id = p.identifier
        if ports[id] != nil { stopEffect() }
        ports[id] = nil
        guard busy, targets.contains(p) else {
            if selected.contains(id) { progress = "" }
            return
        }
        // Keep outstanding acknowledgements on the other links associated with
        // their original command. A late reply must not acknowledge a new write.
        failed = true
        pending.remove(id)
        blockedOff.remove(id)
        if pending.isEmpty && blockedOff.isEmpty { finish(false) }
    }

    private func connectionLost(_ p: CBPeripheral, error: Error?) {
        guard devices.contains(where: { $0 === p }) else { return }
        let id = p.identifier
        clearTimers(id)
        dropChannel(p)
        record(error?.localizedDescription ?? "Отключено • " + String(id.uuidString.suffix(4)))
        if wantsConnection(p) && !paused.contains(id) {
            scheduleReconnect(p)
        } else {
            selected.remove(id)
            if incompatible.contains(id) { status[id] = "Нет канала FFF3" }
            else if paused.contains(id) { status[id] = "Пауза • нажмите для подключения" }
        }
        updateNotice()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        connectionLost(p, error: error)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        connectionLost(p, error: error)
    }
    private func scheduleReconnect(_ p: CBPeripheral) {
        let id = p.identifier
        clearTimers(id)
        if !saved.contains(id), attempts[id, default: 0] >= Self.discoveryLimit {
            selected.remove(id)
            status[id] = "Нет связи • нажмите для повтора"
            updateNotice()
            return
        }
        status[id] = "Восстанавливаю связь…"
        retries[id] = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self, weak p] _ in
            guard let self, let p, self.wantsConnection(p) else { return }
            self.retries[id] = nil
            if self.foreground { self.connect(p) }
        }
    }

    private func checkTimeout(_ p: CBPeripheral) {
        let id = p.identifier
        checks[id]?.invalidate()
        checks[id] = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self, weak p] _ in
            guard let self, let p, self.wantsConnection(p), self.ports[id] == nil else { return }
            self.record("Нет ответа • " + String(id.uuidString.suffix(4)))
            // Some pending attempts never produce a disconnect callback.
            self.scheduleReconnect(p)
            if p.state != .disconnected { self.central.cancelPeripheralConnection(p) }
        }
    }

    private func rejectChannel(_ p: CBPeripheral, error: Error?) {
        let id = p.identifier
        checks.removeValue(forKey: id)?.invalidate()
        if let error {
            record(error.localizedDescription)
            scheduleReconnect(p)
        } else {
            incompatible.insert(id)
            selected.remove(id)
            saved.remove(id)
            record("Нет канала FFF3 • " + String(id.uuidString.suffix(4)))
        }
        central.cancelPeripheralConnection(p)
        updateNotice()
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard wantsConnection(p) else { return }
        guard error == nil, let service = p.services?.first(where: { $0.uuid == CBUUID(string: "FFF0") }) else {
            rejectChannel(p, error: error)
            return
        }
        p.discoverCharacteristics([CBUUID(string: "FFF3")], for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard wantsConnection(p), p.state == .connected, service.uuid == CBUUID(string: "FFF0"),
              p.services?.contains(where: { $0 === service }) == true else { return }
        guard error == nil, let port = service.characteristics?.first(where: {
            $0.uuid == CBUUID(string: "FFF3") && ($0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse))
        }) else {
            rejectChannel(p, error: error)
            return
        }
        let id = p.identifier
        clearTimers(id)
        attempts[id] = nil
        ports[id] = port
        saved.insert(id)
        status[id] = "В группе • Автоподключение"
        record("Подключено • " + String(id.uuidString.suffix(4)))
        updateNotice()
    }
    // A group command must cover the complete selection, even during reconnection.
    var group: Set<UUID> { hasSearched ? saved.union(selected) : [] }
    var ready: Bool { !group.isEmpty && group == Set(ports.keys) }
    var missingDevices: [UUID] {
        guard hasSearched else { return [] }
        return saved.subtracting(devices.map { $0.identifier }).sorted { $0.uuidString < $1.uuidString }
    }

    func forgetMissing(_ id: UUID) {
        guard !busy, missingDevices.contains(id) else { return }
        paused.insert(id)
        saved.remove(id)
        progress = ""
        updateNotice()
    }

    @Published private(set) var effect: LightEffect?
    let preview = EffectPreview()
    @Published var speed: EffectSpeed = .normal
    private var effectTimer: Timer?
    private var effectIDs = [UUID]()
    private var effectGroup = Set<UUID>()
    private var effectMirror = true
    private var effectTime = 0.0
    private var lastTick = 0.0
    private var blockedSince: TimeInterval?
    static let interval = 0.08
    var showingActivity: Bool { busy && currentAction != .effect }

    func startEffect(_ choice: LightEffect, mirror: Bool) {
        guard foreground, ready, !turningOff else { return }
        stopEffect()
        effect = choice
        effectMirror = mirror
        effectGroup = group
        effectIDs = devices.map { $0.identifier }.filter { effectGroup.contains($0) }
        effectTime = 0
        blockedSince = nil
        lastTick = clock()
        record("Эффект • " + choice.rawValue)
        let timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.renderEffect()
        }
        RunLoop.main.add(timer, forMode: .common)
        effectTimer = timer
        renderEffect()
    }

    func stopEffect() {
        guard let choice = effect else { return }
        effectTimer?.invalidate()
        effectTimer = nil
        effect = nil
        effectIDs.removeAll()
        effectGroup.removeAll()
        preview.colors.removeAll()
        progress = ""
        record("Стоп • " + choice.rawValue)
    }

    private func renderEffect() {
        guard let choice = effect else { return }
        guard foreground, ready, group == effectGroup, !turningOff else {
            stopEffect()
            return
        }
        // No backlog. A slow acknowledgement must not cause a jump across the palette.
        guard !busy else { return }
        let now = clock()
        let elapsed = min(0.12, max(0, now - lastTick))
        lastTick = now
        guard devices.allSatisfy({ lamp in
            guard let port = ports[lamp.identifier] else { return true }
            return port.properties.contains(.write) || lamp.canSendWriteWithoutResponse
        }) else {
            if let start = blockedSince {
                if now - start >= 4 {
                    stopEffect()
                    progress = "Bluetooth занят. Повторите эффект."
                    record(progress)
                }
            } else {
                blockedSince = now
            }
            return
        }
        blockedSince = nil
        if !preview.colors.isEmpty { effectTime += elapsed * speed.rate }

        // Compare against the last submitted color so tiny changes accumulate.
        let frame: Frame
        let first = choice.sample(time: effectTime, lamp: 0)
        if choice == .garland || choice == .snow {
            var updates = [UUID:Data]()
            var colors = preview.colors
            for i in effectIDs.indices {
                let color = i == 0 ? first : choice.sample(time: effectTime, lamp: i)
                if i < colors.count {
                    guard colors[i].differs(from: color) else { continue }
                    colors[i] = color
                } else {
                    colors.append(color)
                }
                updates[effectIDs[i]] = color.packet(mirror: effectMirror)
            }
            guard !updates.isEmpty else { return }
            preview.colors = colors
            frame = .individual(updates)
        } else {
            if let previous = preview.colors.first, !previous.differs(from: first) { return }
            preview.colors = Array(repeating: first, count: effectIDs.count)
            frame = .shared(first.packet(mirror: effectMirror))
        }
        begin(Command(frames: [frame], label: choice.rawValue, recipients: effectGroup, action: .effect))
    }

    private enum Frame {
        case shared(Data)
        case individual([UUID: Data])

        func data(for id: UUID) -> Data? {
            switch self {
            case .shared(let data): return data
            case .individual(let values): return values[id]
            }
        }
    }

    private enum Action {
        case on, off, apply, liveColor, liveLevel, effect
        var isLive: Bool { self == .liveColor || self == .liveLevel || self == .effect }
    }

    private struct Command {
        let frames: [Frame]
        let label: String
        let recipients: Set<UUID>
        let action: Action
    }
    // At most a power command followed by the most recent explicit Apply.
    private var commands = [Command]()
    private var blockedOff = Set<UUID>()
    var turningOff: Bool {
        commands.first?.action == .off || (busy && currentAction == .off && commands.first?.action != .on)
    }
    // One pending RGB frame and one brightness frame at most, regardless of drag speed.
    private var liveQueue = [Command]()
    private var currentLabel = ""
    private var currentAction = Action.apply
    private var waitingForCapacity = false
    private var step: Timer?
    @Published private(set) var progress = ""

    func power(_ on: Bool) {
        let frame: [UInt8] = on ? [126,4,4,240,0,1,255,0,239] : [126,4,4,0,0,0,255,0,239]
        send([frame], label: on ? "Включение" : "Выключение", action: on ? .on : .off)
    }

    func send(_ frames: [[UInt8]], label: String) {
        send(frames, label: label, action: .apply)
    }

    func adjustColor(_ rgb: [UInt8]) {
        guard rgb.count == 3 else { return }
        send([[126,0,5,3] + rgb + [0,239]], label: "Цвет", action: .liveColor)
    }

    func adjustBrightness(_ level: UInt8) {
        guard (1...100).contains(level) else { return }
        send([[126,4,1,level,1,255,255,0,239]], label: "Яркость", action: .liveLevel)
    }

    private func send(_ frames: [[UInt8]], label: String, action: Action) {
        guard !ports.isEmpty, action == .off || (ready && foreground) else { return }
        if turningOff && action != .on && action != .off { return }
        if action != .liveLevel { stopEffect() }
        let shared = frames.map { Frame.shared(Data($0)) }
        let command = Command(frames: shared, label: label, recipients: Set(ports.keys), action: action)
        if action.isLive {
            if busy {
                // A frame blocked on peripheral capacity hasn't been written to any lamp yet.
                if waitingForCapacity, currentAction == action, commands.isEmpty,
                   command.recipients == Set(targets.map({ $0.identifier })) {
                    packets = shared
                } else if let index = liveQueue.firstIndex(where: { $0.action == action }) {
                    liveQueue[index] = command
                } else {
                    liveQueue.append(command)
                }
                return
            }
        } else {
            liveQueue.removeAll()
        }
        if busy {
            if action == .apply {
                commands.removeAll { $0.action == .apply }
            } else {
                commands.removeAll()
                if action == .off && currentAction == .off { return }
            }
            commands.append(command)
            if action == .off && waitingForCapacity {
                finish(false)
                return
            }
            progress = "Далее • " + label
            record(progress)
            return
        }
        begin(command)
    }

    private func begin(_ command: Command) {
        guard central.state == .poweredOn, !command.recipients.isEmpty,
              command.action == .off || (foreground && ready && command.recipients == group) else {
            commands.removeAll()
            liveQueue.removeAll()
            progress = "Группа изменилась. Повторите команду."
            record(progress)
            return
        }
        let recipients = command.action == .off ? command.recipients.intersection(ports.keys) : command.recipients
        targets = devices.filter { recipients.contains($0.identifier) }
        busy = true
        failed = false
        currentLabel = command.label
        currentAction = command.action
        if currentAction != .effect {
            progress = currentAction.isLive ? "Регулировка света…" : currentLabel + "…"
        }
        packets = command.frames
        if !currentAction.isLive { record(currentLabel + " • ламп: \(targets.count)") }
        guard !targets.isEmpty, targets.count == recipients.count else { finish(false); return }
        if currentAction == .off {
            blockedOff = recipients
            armDeadline()
            flushOff()
        } else {
            next()
        }
    }

    // Power-off is a single packet. Each writable link can take it immediately,
    // even if another link has no buffer space. Never retry a submitted packet.
    private func flushOff() {
        guard case let .shared(data)? = packets.first else { finish(false); return }
        for p in targets where blockedOff.contains(p.identifier) {
            guard p.state == .connected, let c = ports[p.identifier] else {
                blockedOff.remove(p.identifier)
                failed = true
                continue
            }
            let ack = c.properties.contains(.write)
            guard ack || p.canSendWriteWithoutResponse else { continue }
            blockedOff.remove(p.identifier)
            if ack { pending.insert(p.identifier) }
            p.writeValue(data, for: c, type: ack ? .withResponse : .withoutResponse)
        }
        if blockedOff.isEmpty {
            packets.removeAll()
            if pending.isEmpty { advance() }
        }
    }

    private func next() {
        guard busy, pending.isEmpty else { return }
        guard !failed, targets.allSatisfy({ $0.state == .connected && ports[$0.identifier] != nil }) else {
            finish(false)
            return
        }
        if !packets.isEmpty && currentAction != .off &&
            (!foreground || !ready || Set(targets.map({ $0.identifier })) != group) {
            finish(false)
            return
        }
        if commands.first?.action == .off && !packets.isEmpty {
            finish(false)
            return
        }
        guard let frame = packets.first else { finish(true); return }
        for p in targets {
            guard let c = ports[p.identifier] else { finish(false); return }
            if !c.properties.contains(.write) && !p.canSendWriteWithoutResponse {
                // Keep the whole frame until every peripheral has space.
                if !waitingForCapacity {
                    waitingForCapacity = true
                    armDeadline()
                }
                return
            }
        }
        waitingForCapacity = false
        deadline?.invalidate()
        packets.removeFirst()
        for p in targets {
            // An individual frame omits lamps already displaying the requested color.
            guard let data = frame.data(for: p.identifier) else { continue }
            guard let c = ports[p.identifier] else { finish(false); return }
            let ack = c.properties.contains(.write)
            if ack { pending.insert(p.identifier) }
            p.writeValue(data, for: c, type: ack ? .withResponse : .withoutResponse)
        }
        if pending.isEmpty { advance() }
        else { armDeadline() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard busy, targets.contains(peripheral) else { return }
        if blockedOff.contains(peripheral.identifier) { flushOff() }
        else if waitingForCapacity { next() }
    }

    private func armDeadline() {
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self, self.busy else { return }
            self.record(self.waitingForCapacity || !self.blockedOff.isEmpty ? "Bluetooth занят" : "Нет ответа от лампы")
            for p in self.targets where self.pending.contains(p.identifier) {
                self.ports[p.identifier] = nil
                self.scheduleReconnect(p)
                self.central.cancelPeripheralConnection(p)
            }
            self.finish(false)
        }
        if let deadline { RunLoop.main.add(deadline, forMode: .common) }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard busy, ports[p.identifier] === characteristic, pending.remove(p.identifier) != nil else { return }
        if let error { failed = true; record(error.localizedDescription) }
        if pending.isEmpty && blockedOff.isEmpty {
            if failed { finish(false) } else { advance() }
        }
    }

    private func advance() {
        deadline?.invalidate()
        // The repeating effect clock already paces writes. Only manual traffic
        // queued behind an effect needs an additional inter-packet delay.
        if currentAction == .effect && commands.isEmpty && liveQueue.isEmpty {
            finish(true)
            return
        }
        let pause = currentAction.isLive ? 0.05 : (currentAction == .on ? 0.35 : 0.15)
        let timer = Timer.scheduledTimer(withTimeInterval: pause, repeats: false) { [weak self] _ in
            self?.next()
        }
        // Keep pacing BLE writes while UIKit is tracking a finger on a slider.
        RunLoop.main.add(timer, forMode: .common)
        step = timer
    }

    private func finish(_ ok: Bool) {
        deadline?.invalidate()
        step?.invalidate()
        waitingForCapacity = false
        pending.removeAll()
        blockedOff.removeAll()
        packets.removeAll()
        if !ok { stopEffect() }
        if !ok || !foreground { liveQueue.removeAll() }
        if ok, commands.isEmpty, !liveQueue.isEmpty {
            // A lamp can join while a previous write is awaiting its ACK.
            // Only events from the current group can start the next burst.
            liveQueue.removeAll { $0.recipients != group }
            if ready && !liveQueue.isEmpty {
                let frame = liveQueue.removeFirst()
                begin(frame)
                return
            }
            liveQueue.removeAll()
        }
        busy = false
        if currentAction != .effect || !ok {
            if ok {
                progress = "Отправлено • \(targets.count) из \(group.count)"
            } else {
                progress = commands.first?.action == .off ? "Прервано для выключения" : "Сбой отправки. Проверьте подключение."
            }
            record(currentLabel + " • " + progress)
        }
        targets.removeAll()
        // Never replay an on/color request after a link failure or reconnect.
        if !ok { commands.removeAll { $0.action != .off } }
        if !commands.isEmpty {
            let following = commands.removeFirst()
            begin(following)
        }
    }
}

// Only the preview subscribes to animation frames, not the entire list.
final class EffectPreview: ObservableObject {
    @Published var colors = [LampColor]()
}

struct LampColor: Equatable {
    let red, green, blue: UInt8

    init(_ rgb: Int) {
        red = UInt8((rgb >> 16) & 255)
        green = UInt8((rgb >> 8) & 255)
        blue = UInt8(rgb & 255)
    }

    func blend(to next: LampColor, fraction: Double) -> LampColor {
        let f = min(1, max(0, fraction))
        func mix(_ a: UInt8, _ b: UInt8) -> Int {
            Int((Double(a) + (Double(b) - Double(a)) * f).rounded())
        }
        return LampColor((mix(red, next.red) << 16) | (mix(green, next.green) << 8) | mix(blue, next.blue))
    }

    func differs(from other: LampColor) -> Bool {
        abs(Int(red) - Int(other.red)) >= 4 || abs(Int(green) - Int(other.green)) >= 4 ||
            abs(Int(blue) - Int(other.blue)) >= 4
    }

    func packet(mirror: Bool) -> Data {
        Data([126, 0, 5, 3, red, mirror ? blue : green, mirror ? green : blue, 0, 239])
    }
}

enum EffectSpeed: String, CaseIterable {
    case slow = "Медленно", normal = "Обычно", fast = "Быстро"
    var rate: Double {
        switch self {
        case .slow: return 0.5
        case .normal: return 1
        case .fast: return 2
        }
    }
}

enum LightEffect: String, CaseIterable {
    case newYear = "Новый год", garland = "Гирлянда", snow = "Снегопад"
    case fire = "Камин", aurora = "Сияние", rainbow = "Радуга"

    private static let palettes = Dictionary(uniqueKeysWithValues: allCases.map { choice in
        let colors: [Int]
        switch choice {
        case .newYear: colors = [0xFF1026, 0xFFB722, 0x00D45A, 0xFFE4A0]
        case .garland: colors = [0xFF1444, 0x19EC66, 0x387AFF, 0xFFD223, 0xDE37FF]
        case .snow: colors = [0x4176C5, 0xA0E9FF, 0xFFFFFF, 0x76B6FF, 0x466BB9]
        case .fire: colors = [0xE52B03, 0xFF7D13, 0xEB4004, 0xFFAC32, 0xFF5807, 0xC42702]
        case .aurora: colors = [0x00EE91, 0x00CADB, 0x4350FF, 0xAB34ED, 0x1257CA]
        case .rainbow: colors = [0xFF1010, 0xFF8000, 0xFFED00, 0x05FF36, 0x00D9FF, 0x2D3CFF, 0xCE00FE]
        }
        return (choice, colors.map(LampColor.init))
    })

    var palette: [LampColor] { Self.palettes[self]! }

    // All lamps sample the same clock. Only the garland and snow shift by lamp.
    func sample(time: Double, lamp: Int) -> LampColor {
        let colors = palette
        let position: Double
        switch self {
        case .newYear: position = time / 2
        case .garland: position = time / 1.6 + Double(lamp)
        case .snow: position = time / 1.4 + Double(lamp) * 1.7
        case .fire: position = time / 1.0
        case .aurora: position = time / 3.6
        case .rainbow: position = time / 2.0
        }
        let index = Int(position) % colors.count
        // A short hold around each festive color keeps the palette recognizable.
        let hold = (self == .newYear || self == .garland) ? 0.10 : 0
        let f = min(1, max(0, (position - floor(position) - hold) / (1 - 2 * hold)))
        let eased = f * f * (3 - 2 * f)
        return colors[index].blend(to: colors[(index + 1) % colors.count], fraction: eased)
    }
}

private struct Preset: Identifiable, Codable {
    let id: UUID
    let name: String
    let hue: Double
    let saturation: Double
    let level: Double

    // Keep damaged entries in storage, but never feed them to a slider or UInt8.
    static func visible(in data: Data) -> [Preset] {
        guard let items = try? JSONDecoder().decode([Preset].self, from: data) else { return [] }
        var seen = Set<UUID>()
        return items.filter {
            (0...1).contains($0.hue) && (0...1).contains($0.saturation) &&
            (1...100).contains($0.level) && seen.insert($0.id).inserted
        }
    }
}

struct Panel: View {
    @StateObject private var lights = Lights()
    @State private var hue = 0.075
    @State private var saturation = 1.0
    @State private var level = 1.0
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("mirrorOA20") private var mirror = true
    @AppStorage("presets.v1") private var presetData = Data()
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var storageError = false

    private var tint: Color { Color(hue: hue, saturation: saturation, brightness: 1) }

    // Presets and preview always use the visible hue, independent of slider direction.
    private func reflect(_ value: Double) -> Double {
        mirror ? 1 - value : value
    }

    private var huePosition: Binding<Double> {
        Binding(get: { reflect(hue) }, set: { value in
            let angle = reflect(value)
            hue = angle
            lights.adjustColor(rgb(hue: angle, saturation: saturation))
        })
    }

    private var saturationPosition: Binding<Double> {
        Binding(get: { saturation }, set: { value in
            saturation = value
            lights.adjustColor(rgb(hue: hue, saturation: value))
        })
    }

    private var brightnessPosition: Binding<Double> {
        Binding(get: { level }, set: { value in
            level = value
            lights.adjustBrightness(UInt8(value.rounded()))
        })
    }

    private var spectrum: some View {
        let stops = (0...12).map { index in
            Color(hue: reflect(Double(index) / 12), saturation: 1, brightness: 1)
        }
        return Slider(value: huePosition)
            .tint(.clear)
            .background {
                LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)
                    .frame(height: 10).clipShape(Capsule())
                    .padding(.horizontal, 12)
            }
            .accessibilityLabel("Оттенок")
            .accessibilityValue("\(Int((hue * 360).rounded()))°")
    }

    private func rgb(hue: Double, saturation: Double) -> [UInt8] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        let color = UIColor(hue: CGFloat(hue), saturation: CGFloat(saturation), brightness: 1, alpha: 1)
        guard color.getRed(&r, green: &g, blue: &b, alpha: nil) else { return [] }
        // Reflect HSV around red for controllers with swapped green and blue.
        let channels = mirror ? [r, b, g] : [r, g, b]
        return channels.map { UInt8((min(1, max(0, $0)) * 255).rounded()) }
    }

    private func apply() {
        let rgb = self.rgb(hue: hue, saturation: saturation)
        guard rgb.count == 3 else { return }
        lights.send([[126,0,5,3] + rgb + [0,239], [126,4,1,UInt8(level),1,255,255,0,239]], label: "Цвет \(rgb) • \(Int(level))%")
    }

    private var presets: [Preset] {
        Preset.visible(in: presetData)
    }

    private func updatePresets(_ change: (inout [Preset]) -> Void) {
        do {
            var items: [Preset] = []
            if !presetData.isEmpty {
                items = try JSONDecoder().decode([Preset].self, from: presetData)
            }
            change(&items)
            presetData = try JSONEncoder().encode(items)
        } catch {
            storageError = true
        }
    }

    private var presetSection: some View {
        Section {
            Button {
                presetName = ""
                namingPreset = true
            } label: {
                Label("Сохранить пресет", systemImage: "plus.circle")
            }
            .alert("Новый пресет", isPresented: $namingPreset) {
                TextField("Например, Вечер", text: $presetName)
                Button("Отмена", role: .cancel) {}
                Button("Сохранить") {
                    let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                    updatePresets { items in
                        items.insert(Preset(id: UUID(), name: name, hue: hue, saturation: saturation, level: level), at: 0)
                    }
                }
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !presets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(presets) { preset in
                            Button {
                                lights.stopEffect()
                                hue = preset.hue
                                saturation = preset.saturation
                                level = preset.level
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color(hue: preset.hue, saturation: preset.saturation, brightness: 1))
                                        .frame(width: 20, height: 20)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(preset.name).lineLimit(1)
                                        Text("\(Int(preset.level))%").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 12).frame(height: 48)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Загрузить в предпросмотр")
                            .contextMenu {
                                Button(role: .destructive) {
                                    updatePresets { items in items.removeAll { $0.id == preset.id } }
                                } label: {
                                    Label("Удалить пресет", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        } header: { Text("Пресеты") }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                if lights.showingActivity || (!lights.ready && !lights.group.isEmpty) {
                    ProgressView().controlSize(.small)
                }
                if let active = lights.effect {
                    Label(active.rawValue, systemImage: "sparkles")
                } else if lights.busy || !lights.progress.isEmpty {
                    Text(lights.progress)
                } else if lights.group.isEmpty {
                    if !lights.bluetoothReady {
                        Text(lights.notice)
                    } else if lights.scanning {
                        Text("Ищу лампы…")
                    } else {
                        Button { lights.scan() } label: {
                            Label("Поиск", systemImage: "magnifyingglass")
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.borderless)
                        .font(.body)
                    }
                } else {
                    Text("Готово ламп: \(lights.ports.count) из \(lights.group.count)")
                }
                Spacer()
            }.font(.footnote).foregroundStyle(.secondary)
            Button(action: apply) {
                Label("Применить ко всей группе", systemImage: "lightbulb.2.fill")
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .disabled(!lights.ready || lights.turningOff)
            HStack {
                Button { lights.power(true) } label: {
                    Text("Включить").frame(maxWidth: .infinity, minHeight: 34)
                }.disabled(!lights.ready)
                Button { lights.power(false) } label: {
                    Text("Выключить").frame(maxWidth: .infinity, minHeight: 34)
                }.disabled(lights.ports.isEmpty)
            }.buttonStyle(.bordered)
            if !lights.ready && !lights.group.isEmpty {
                Text("Жду всю группу. Если лампа недоступна, нажмите на неё в списке, чтобы убрать из группы.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func displayColor(_ shade: LampColor) -> Color {
        Color(red: Double(shade.red) / 255, green: Double(shade.green) / 255, blue: Double(shade.blue) / 255)
    }

    @ViewBuilder private var preview: some View {
        if lights.effect != nil {
            EffectStrip(model: lights.preview)
        } else {
            RoundedRectangle(cornerRadius: 14)
                .fill(RadialGradient(colors: [tint, tint.opacity(0.16)], center: .center, startRadius: 3, endRadius: 205))
                .opacity(0.18 + level/125)
        }
    }

    private func effectButton(_ choice: LightEffect) -> some View {
        let active = lights.effect == choice
        return Button {
            if active { lights.stopEffect() }
            else { lights.startEffect(choice, mirror: mirror) }
        } label: {
            VStack(spacing: 7) {
                LinearGradient(colors: choice.palette.map(displayColor), startPoint: .leading, endPoint: .trailing)
                    .frame(height: 7).clipShape(Capsule())
                HStack(spacing: 4) {
                    Image(systemName: active ? "stop.fill" : "play.fill").font(.caption2)
                    Text(choice.rawValue).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, 7).frame(maxWidth: .infinity, minHeight: 54)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!lights.ready || lights.turningOff)
        .accessibilityLabel((active ? "Остановить " : "Запустить ") + choice.rawValue)
    }

    private var effectsSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                ForEach(LightEffect.allCases, id: \.self) { choice in
                    effectButton(choice)
                }
            }
            if lights.effect != nil {
                Picker("Скорость", selection: $lights.speed) {
                    ForEach(EffectSpeed.allCases, id: \.self) { speed in
                        Text(speed.rawValue).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                Button { lights.stopEffect() } label: {
                    Label("Остановить эффект", systemImage: "stop.circle.fill")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
            }
        } header: { Text("Эффекты") }
    }

    private var palette: some View {
        Section {
            preview.frame(height: 52)
            spectrum
            VStack {
                LabeledContent("Насыщенность", value: "\(Int(saturation*100))%")
                Slider(value: saturationPosition).tint(tint)
                LabeledContent("Яркость", value: "\(Int(level))%")
                Slider(value: brightnessPosition, in: 1...100, step: 1).tint(tint)
            }
            controls
        }
    }

    var body: some View {
        List {
            palette
            effectsSection
            presetSection
            Section {
                HStack {
                    Text("В группе · \(lights.ports.count)").font(.headline)
                    Spacer()
                    Button(lights.scanning ? "Стоп" : "Поиск") { lights.scan() }
                        .disabled(!lights.bluetoothReady)
                }
                ForEach(lights.devices, id: \.identifier) { p in
                    Button { lights.toggle(p) } label: {
                        HStack {
                            Image(systemName: lights.ports[p.identifier] == nil ? "circle" : "checkmark.circle.fill")
                            VStack(alignment: .leading) {
                                Text((p.name ?? "OA20") + " · " + String(p.identifier.uuidString.suffix(4)))
                                Text(lights.status[p.identifier] ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                ForEach(lights.missingDevices, id: \.self) { id in
                    Button("Убрать недоступную лампу · \(id.uuidString.suffix(4))") {
                        lights.forgetMissing(id)
                    }
                }
            } footer: { Text(lights.notice) }
            .disabled(lights.showingActivity)
            Section {
                Toggle("Зеркальная палитра", isOn: $mirror)
                    .onChange(of: mirror) { _ in lights.stopEffect() }
            }
            DisclosureGroup("Журнал Bluetooth") {
                Text("Версия " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.6"))
                    .font(.caption).foregroundStyle(.secondary)
                if lights.log.isEmpty {
                    Text("Пока нет событий").foregroundStyle(.secondary)
                } else {
                    Text(lights.log.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item: lights.log.joined(separator: "\n"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .modifier(CompactList())
        .onAppear { lights.setForeground(scenePhase != .background) }
        .onChange(of: scenePhase) { phase in
            if phase != .inactive { lights.setForeground(phase == .active) }
        }
        .preferredColorScheme(.dark)
        .alert("Не удалось сохранить пресеты", isPresented: $storageError) {
            Button("ОК", role: .cancel) {}
        }
    }
}

private struct EffectStrip: View {
    @ObservedObject var model: EffectPreview

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(model.colors.enumerated()), id: \.offset) { _, shade in
                Color(red: Double(shade.red) / 255, green: Double(shade.green) / 255, blue: Double(shade.blue) / 255)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .animation(.linear(duration: Lights.interval), value: model.colors)
    }
}

private struct CompactList: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .contentMargins(.top, 6, for: .scrollContent)
                .listSectionSpacing(12)
        } else {
            content
        }
    }
}
