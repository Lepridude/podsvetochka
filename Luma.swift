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
    @Published var scanning = false
    @Published var busy = false
    @Published var log = [String]()
    private var stop: Timer?
    private var targets = [CBPeripheral]()
    private var packets = [Data]()
    private var pending = Set<UUID>()
    private var deadline: Timer?
    private var failed = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }
    func record(_ message: String) {
        log.insert(Date().formatted(date: .omitted, time: .standard) + "  " + message, at: 0)
        log = Array(log.prefix(60))
    }
    // Remember only devices selected by the user that exposed the expected write channel.
    private static let groupKey = "lights.oa20.group.v1"
    @Published private var saved = Set((UserDefaults.standard.stringArray(forKey: Lights.groupKey) ?? [])
        .compactMap { UUID(uuidString: $0) }) {
        didSet {
            UserDefaults.standard.set(saved.map { $0.uuidString }.sorted(), forKey: Lights.groupKey)
        }
    }
    @Published private var selected = Set<UUID>()
    private var retries = [UUID:Timer]()

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            resumeConnections()
            return
        }
        stop?.invalidate()
        for retry in retries.values { retry.invalidate() }
        retries.removeAll()
        selected.removeAll()
        queued = nil
        scanning = false
        devices.removeAll()
        ports.removeAll()
        status.removeAll()
        if busy { finish(false) }
        progress = ""
        notice = central.state == .unauthorized ? "Разрешите Bluetooth для Luma в Настройках" : "Bluetooth недоступен"
    }

    func resumeConnections() {
        guard central.state == .poweredOn else { return }
        let missing = saved.subtracting(devices.map { $0.identifier })
        if !missing.isEmpty {
            devices.append(contentsOf: central.retrievePeripherals(withIdentifiers: Array(missing)))
        }
        for p in devices where saved.contains(p.identifier) && !selected.contains(p.identifier) {
            connect(p)
        }
        // Also look for new OA20 lamps when the saved group is already known.
        if !scanning && !busy { scan() }
        else if !scanning { updateNotice() }
    }

    private func updateNotice() {
        if scanning { notice = "Ищу OA20…" }
        else if !ports.isEmpty { notice = "Нажмите на лампу, чтобы отключить её и убрать из автоподключения." }
        else if !selected.isEmpty { notice = "Ожидаю лампы. Нажмите на лампу для отмены." }
        else if devices.isEmpty { notice = "Лампы не найдены. Проверьте питание и повторите поиск." }
        else { notice = "Выберите лампы. Luma запомнит их для автоподключения." }
    }

    func scan() {
        guard central.state == .poweredOn else { return }
        stop?.invalidate()
        if scanning {
            central.stopScan()
            scanning = false
            updateNotice()
            return
        }
        devices.removeAll { $0.state == .disconnected && !selected.contains($0.identifier) }
        scanning = true
        updateNotice()
        central.scanForPeripherals(withServices: nil)
        stop = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            if self?.scanning == true { self?.scan() }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String:Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        guard scanning, saved.contains(p.identifier) || name.uppercased().contains("OA20"),
              !devices.contains(where: { $0.identifier == p.identifier }) else { return }
        devices.append(p)
        status[p.identifier] = "Нажмите для подключения"
        record("Найдено: " + name)
        if saved.contains(p.identifier) { connect(p) }
    }

    private func connect(_ p: CBPeripheral) {
        guard central.state == .poweredOn, p.state == .disconnected else { return }
        if !busy { progress = "" }
        selected.insert(p.identifier)
        p.delegate = self
        status[p.identifier] = saved.contains(p.identifier) ? "Автоподключение…" : "Подключение…"
        // Core Bluetooth keeps the request pending until the lamp is in range.
        central.connect(p)
        updateNotice()
    }

    func toggle(_ p: CBPeripheral) {
        let id = p.identifier
        guard selected.contains(id) || saved.contains(id) else { connect(p); return }
        progress = ""
        selected.remove(id)
        saved.remove(id)
        retries.removeValue(forKey: id)?.invalidate()
        ports[id] = nil
        status[id] = "Отключено"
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
        status[p.identifier] = "Проверка…"
        p.discoverServices(nil)
    }

    private func connectionLost(_ p: CBPeripheral, error: Error?) {
        guard devices.contains(where: { $0 === p }) else { return }
        let id = p.identifier
        ports[id] = nil
        if targets.contains(p) && busy { finish(false) }
        else if selected.contains(id) { progress = "" }
        record(error?.localizedDescription ?? "Отключено • " + String(id.uuidString.suffix(4)))
        if wantsConnection(p) && saved.contains(id) {
            status[id] = "Восстанавливаю связь…"
            retries[id]?.invalidate()
            retries[id] = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self, weak p] _ in
                guard let self, let p, self.wantsConnection(p) else { return }
                self.retries[id] = nil
                self.connect(p)
            }
        } else {
            selected.remove(id)
            status[id] = "Отключено"
        }
        updateNotice()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        connectionLost(p, error: error)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        connectionLost(p, error: error)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard wantsConnection(p) else { return }
        status[p.identifier] = "Канал FFF3 не найден"
        for service in p.services ?? [] { p.discoverCharacteristics(nil, for: service) }
        if let error { record(error.localizedDescription) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard wantsConnection(p) else { return }
        if let error { record(error.localizedDescription) }
        for c in service.characteristics ?? [] {
            let writable = c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse)
            record("\(p.identifier.uuidString.suffix(4))  \(service.uuid) / \(c.uuid)" + (writable ? " • запись" : ""))
            if service.uuid == CBUUID(string:"FFF0"), c.uuid == CBUUID(string:"FFF3"), writable, p.state == .connected {
                ports[p.identifier] = c
                saved.insert(p.identifier)
                status[p.identifier] = "В группе • Автоподключение"
                updateNotice()
            }
        }
    }
    // A group command must cover the complete selection, even during reconnection.
    var group: Set<UUID> { saved.union(selected) }
    var ready: Bool { !group.isEmpty && group == Set(ports.keys) }
    var missingDevices: [UUID] {
        saved.subtracting(devices.map { $0.identifier }).sorted { $0.uuidString < $1.uuidString }
    }

    func forgetMissing(_ id: UUID) {
        guard !busy, missingDevices.contains(id) else { return }
        saved.remove(id)
        progress = ""
        updateNotice()
    }

    private enum Action { case on, off, apply }

    private struct Command {
        let frames: [[UInt8]]
        let label: String
        let recipients: Set<UUID>
        let action: Action
    }
    private var queued: Command?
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

    private func send(_ frames: [[UInt8]], label: String, action: Action) {
        guard !ports.isEmpty, action == .off || ready else { return }
        let command = Command(frames: frames, label: label, recipients: Set(ports.keys), action: action)
        if busy {
            // Keep the latest intent, e.g. Apply immediately after Power On.
            queued = command
            progress = "Далее • " + label
            record(progress)
            return
        }
        begin(command)
    }

    private func begin(_ command: Command) {
        guard central.state == .poweredOn, !command.recipients.isEmpty,
              command.action == .off || (ready && command.recipients == group) else {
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
        progress = currentLabel + "…"
        packets = command.frames.map { Data($0) }
        record(currentLabel + " • ламп: \(targets.count)")
        guard !targets.isEmpty, targets.count == recipients.count else { finish(false); return }
        next()
    }

    private func next() {
        guard busy, pending.isEmpty else { return }
        guard !failed, targets.allSatisfy({ $0.state == .connected && ports[$0.identifier] != nil }) else {
            finish(false)
            return
        }
        if queued?.action == .off && !packets.isEmpty {
            finish(false)
            return
        }
        guard let data = packets.first else { finish(true); return }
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
            guard let c = ports[p.identifier] else { finish(false); return }
            let ack = c.properties.contains(.write)
            if ack { pending.insert(p.identifier) }
            p.writeValue(data, for: c, type: ack ? .withResponse : .withoutResponse)
        }
        if pending.isEmpty { advance() }
        else { armDeadline() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard waitingForCapacity, targets.contains(peripheral) else { return }
        next()
    }

    private func armDeadline() {
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self, self.busy else { return }
            self.record(self.waitingForCapacity ? "Bluetooth занят" : "Нет ответа от лампы")
            for p in self.targets where self.pending.contains(p.identifier) {
                self.ports[p.identifier] = nil
                self.central.cancelPeripheralConnection(p)
            }
            self.finish(false)
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard busy, ports[p.identifier] === characteristic, pending.remove(p.identifier) != nil else { return }
        if let error { failed = true; record(error.localizedDescription) }
        if pending.isEmpty { advance() }
    }

    private func advance() {
        deadline?.invalidate()
        let pause = currentAction == .on ? 0.35 : 0.15
        step = Timer.scheduledTimer(withTimeInterval: pause, repeats: false) { [weak self] _ in
            self?.next()
        }
    }

    private func finish(_ ok: Bool) {
        deadline?.invalidate()
        step?.invalidate()
        waitingForCapacity = false
        pending.removeAll()
        packets.removeAll()
        busy = false
        if ok {
            progress = "Отправлено • \(targets.count) из \(group.count)"
        } else {
            progress = queued?.action == .off ? "Прервано для выключения" : "Сбой отправки. Проверьте подключение."
        }
        record(currentLabel + " • " + progress)
        targets.removeAll()
        let following = queued
        queued = nil
        // Never replay an on/color request after a link failure or reconnect.
        if let following, ok || following.action == .off { begin(following) }
    }
}

private struct Preset: Identifiable, Codable {
    let id: UUID
    let name: String
    let hue: Double
    let saturation: Double
    let level: Double
}

struct Panel: View {
    @StateObject private var lights = Lights()
    @State private var hue = 0.075
    @State private var saturation = 0.72
    @State private var level = 55.0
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
        Binding(get: { reflect(hue) }, set: { hue = reflect($0) })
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

    private func apply() {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        guard UIColor(hue: CGFloat(hue), saturation: CGFloat(saturation), brightness: 1, alpha: 1).getRed(&r, green: &g, blue: &b, alpha: nil) else { return }
        // Reflect HSV around red for controllers with swapped green and blue.
        let channels = mirror ? [r, b, g] : [r, g, b]
        let rgb = channels.map { UInt8(($0 * 255).rounded()) }
        lights.send([[126,0,5,3] + rgb + [0,239], [126,4,1,UInt8(level),1,255,255,0,239]], label: "Цвет \(rgb) • \(Int(level))%")
    }

    private var presets: [Preset] {
        (try? JSONDecoder().decode([Preset].self, from: presetData)) ?? []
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
                if lights.busy || (!lights.ready && !lights.group.isEmpty) {
                    ProgressView().controlSize(.small)
                }
                if lights.busy || !lights.progress.isEmpty {
                    Text(lights.progress)
                } else if lights.group.isEmpty {
                    Text(lights.scanning ? "Ищу лампы…" : "Выберите лампы ниже")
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
            .disabled(!lights.ready)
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

    private var palette: some View {
        Section {
            RoundedRectangle(cornerRadius: 18)
                .fill(RadialGradient(colors: [tint, tint.opacity(0.16)], center: .center, startRadius: 3, endRadius: 205))
                .opacity(0.18 + level/125).frame(height: 95)
            spectrum
            VStack {
                LabeledContent("Насыщенность", value: "\(Int(saturation*100))%")
                Slider(value: $saturation).tint(tint)
                LabeledContent("Яркость", value: "\(Int(level))%")
                Slider(value: $level, in: 1...100, step: 1).tint(tint)
            }
            controls
        } header: { Text("Предпросмотр") }
    }

    var body: some View {
        NavigationStack {
            List {
                palette
                presetSection
                Section {
                    HStack {
                        Text("В группе · \(lights.ports.count)").font(.headline)
                        Spacer()
                        Button(lights.scanning ? "Стоп" : "Поиск") { lights.scan() }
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
                .disabled(lights.busy)
                Section {
                    Toggle("Зеркальная палитра", isOn: $mirror)
                }
                DisclosureGroup("Журнал Bluetooth") {
                    Text(lights.log.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item: lights.log.joined(separator: "\n"))
                }
            }
            .navigationTitle("Luma")
            .onChange(of: scenePhase) { phase in
                if phase == .active { lights.resumeConnections() }
            }
            .preferredColorScheme(.dark)
            .alert("Не удалось сохранить пресеты", isPresented: $storageError) {
                Button("ОК", role: .cancel) {}
            }
        }
    }
}
