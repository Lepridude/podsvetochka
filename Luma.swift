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
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { notice = "Нажмите «Поиск» рядом с лампами" }
        else {
            scanning = false
            devices.removeAll()
            ports.removeAll()
            status.removeAll()
            if busy { finish(false) }
            notice = central.state == .unauthorized ? "Разрешите Bluetooth для Luma в Настройках" : "Bluetooth недоступен"
        }
    }
    func scan() {
        guard central.state == .poweredOn else { return }
        stop?.invalidate()
        if scanning {
            central.stopScan()
            scanning = false
            notice = "Найдено устройств OA20: \(devices.count)"
            return
        }
        devices.removeAll { $0.state == .disconnected }
        scanning = true
        notice = "Ищу OA20…"
        central.scanForPeripherals(withServices: nil)
        stop = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            if self?.scanning == true { self?.scan() }
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String:Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        guard name.uppercased().contains("OA20"), !devices.contains(where: { $0.identifier == p.identifier }) else { return }
        devices.append(p)
        status[p.identifier] = "Нажмите для подключения"
        record("Найдено: " + name)
    }
    func toggle(_ p: CBPeripheral) {
        if p.state == .disconnected {
            p.delegate = self
            status[p.identifier] = "Подключение…"
            central.connect(p)
        } else {
            ports[p.identifier] = nil
            central.cancelPeripheralConnection(p)
            status[p.identifier] = "Отключение…"
        }
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        status[p.identifier] = "Проверка…"
        p.discoverServices(nil)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        status[p.identifier] = "Ошибка подключения"
        record(error?.localizedDescription ?? "Нет связи")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        ports[p.identifier] = nil
        status[p.identifier] = "Отключено"
        record("Отключено • " + String(p.identifier.uuidString.suffix(4)))
        if targets.contains(p) && busy { finish(false) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        status[p.identifier] = "Канал FFF3 не найден"
        for service in p.services ?? [] { p.discoverCharacteristics(nil, for: service) }
        if let error { record(error.localizedDescription) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error { record(error.localizedDescription) }
        for c in service.characteristics ?? [] {
            let writable = c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse)
            record("\(p.identifier.uuidString.suffix(4))  \(service.uuid) / \(c.uuid)" + (writable ? " • запись" : ""))
            if service.uuid == CBUUID(string:"FFF0"), c.uuid == CBUUID(string:"FFF3"), writable, p.state == .connected {
                ports[p.identifier] = c
                status[p.identifier] = "В группе • FFF3"
            }
        }
    }
    func send(_ frames: [[UInt8]], label: String) {
        guard !busy, !ports.isEmpty else { return }
        targets = devices.filter { ports[$0.identifier] != nil }
        guard targets.count == ports.count else { return }
        busy = true
        failed = false
        packets = frames.map { Data($0) }
        record(label + " • ламп: \(targets.count)")
        next()
    }
    private func next() {
        guard busy else { return }
        guard !failed, targets.allSatisfy({ $0.state == .connected && ports[$0.identifier] != nil }) else { finish(false); return }
        if packets.isEmpty { finish(true); return }
        let data = packets.removeFirst()
        for p in targets {
            guard let c = ports[p.identifier] else { finish(false); return }
            if !c.properties.contains(.write) && !p.canSendWriteWithoutResponse { finish(false); return }
        }
        for p in targets {
            guard let c = ports[p.identifier] else { continue }
            let ack = c.properties.contains(.write)
            if ack { pending.insert(p.identifier) }
            p.writeValue(data, for: c, type: ack ? .withResponse : .withoutResponse)
        }
        if pending.isEmpty { advance() }
        else {
            deadline = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
                guard let self else { return }
                for p in self.targets where self.pending.contains(p.identifier) {
                    self.ports[p.identifier] = nil
                    self.central.cancelPeripheralConnection(p)
                }
                self.finish(false)
            }
        }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard busy, pending.remove(p.identifier) != nil else { return }
        if let error { failed = true; record(error.localizedDescription) }
        if pending.isEmpty { advance() }
    }
    private var step: Timer?
    private func advance() {
        deadline?.invalidate()
        step = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in self?.next() }
    }
    private func finish(_ ok: Bool) {
        deadline?.invalidate()
        step?.invalidate()
        pending.removeAll()
        busy = false
        notice = ok ? "Отправлено: \(targets.count). Проверьте свет." : "Сбой отправки. Проверьте группу."
        record(notice)
        targets.removeAll()
    }
}

private struct Preset: Identifiable, Codable {
    let id: UUID
    let name: String
    let hue: Double
    let saturation: Double
    let level: Double
}

// The two samples are screen colors of the same patch of wall under different lighting.
private struct WallPreview {
    static let darkGreen = 0x193628
    static let litGreen = 0x82C99C
    private let ambient: SIMD3<Double>
    private let reflected: SIMD3<Double>

    init(unlit: Int, white: Int) {
        let base = Self.linearRGB(unlit)
        ambient = base
        let delta = Self.linearRGB(white) - base
        // A lamp can add light but cannot darken the room.
        reflected = SIMD3(max(0, delta.x), max(0, delta.y), max(0, delta.z))
    }

    private static func linearRGB(_ hex: Int) -> SIMD3<Double> {
        func component(_ shift: Int) -> Double {
            let value = Double((hex >> shift) & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return SIMD3(component(16), component(8), component(0))
    }

    static func sample(_ hex: Int) -> Color {
        let rgb = linearRGB(hex)
        return Color(.sRGBLinear, red: rgb.x, green: rgb.y, blue: rgb.z)
    }

    static func picker(_ value: Binding<Int>) -> Binding<Color> {
        Binding(get: { sample(value.wrappedValue) }, set: { color in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let rgb = UIColor(color).cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  rgb.count >= 3 else { return }
            func byte(_ i: Int) -> Int { Int((min(1, max(0, rgb[i])) * 255).rounded()) }
            value.wrappedValue = (byte(0) << 16) | (byte(1) << 8) | byte(2)
        })
    }

    func color(hue: Double, saturation: Double, level: Double) -> Color {
        // Approximate the RGB controller as three independent linear PWM channels.
        let lamp = UIColor(hue: CGFloat(hue), saturation: CGFloat(saturation), brightness: 1, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        lamp.getRed(&r, green: &g, blue: &b, alpha: nil)
        let drive = SIMD3(Double(r), Double(g), Double(b)) * (level / 100)
        let rgb = ambient + reflected * drive
        return Color(.sRGBLinear, red: rgb.x, green: rgb.y, blue: rgb.z)
    }
}

struct Panel: View {
    @StateObject private var lights = Lights()
    @State private var hue = 0.075
    @State private var saturation = 0.72
    @State private var level = 55.0
    @State private var enabled = false
    @AppStorage("wall.preview") private var onWall = true
    @AppStorage("wall.unlit") private var unlitWall = WallPreview.darkGreen
    @AppStorage("wall.white") private var whiteWall = WallPreview.litGreen
    @AppStorage("mirrorOA20") private var mirror = true
    @AppStorage("presets.v1") private var presetData = Data()
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var storageError = false

    private var wall: WallPreview? {
        onWall ? WallPreview(unlit: unlitWall, white: whiteWall) : nil
    }

    private func swatch(hue: Double, saturation: Double, level: Double) -> Color {
        wall?.color(hue: hue, saturation: saturation, level: level)
            ?? Color(hue: hue, saturation: saturation, brightness: 1)
    }

    private var tint: Color { swatch(hue: hue, saturation: saturation, level: level) }
    private var locked: Bool { !enabled || lights.ports.isEmpty || lights.busy }

    // Presets and preview always use the visible hue, independent of slider direction.
    private func reflect(_ value: Double) -> Double {
        mirror ? 1 - value : value
    }

    private var huePosition: Binding<Double> {
        Binding(get: { reflect(hue) }, set: { hue = reflect($0) })
    }

    private var spectrum: some View {
        let surface = wall
        let stops = (0...48).map { index -> Color in
            let angle = reflect(Double(index) / 48)
            return surface?.color(hue: angle, saturation: saturation, level: level)
                ?? Color(hue: angle, saturation: 1, brightness: 1)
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
                                        .fill(swatch(hue: preset.hue, saturation: preset.saturation, level: preset.level))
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

    private var wallSettings: some View {
        DisclosureGroup("Настроить цвет стены") {
            ColorPicker("Без подсветки", selection: WallPreview.picker($unlitWall), supportsOpacity: false)
            ColorPicker("Под белым светом", selection: WallPreview.picker($whiteWall), supportsOpacity: false)
            Text("Подбери цвет одного участка стены сначала без ламп, затем при насыщенности 0% и яркости 100%. Оставь остальной свет в комнате одинаковым.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Вернуть тёмно-зелёную стену") {
                unlitWall = WallPreview.darkGreen
                whiteWall = WallPreview.litGreen
            }.buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let wall {
            let center = wall.color(hue: hue, saturation: saturation, level: level)
            let edge = WallPreview.sample(unlitWall)
            RoundedRectangle(cornerRadius: 18)
                .fill(RadialGradient(colors: [center, edge], center: .center, startRadius: 24, endRadius: 205))
                .frame(height: 95)
                .accessibilityLabel("Примерный цвет на стене")
        } else {
            RoundedRectangle(cornerRadius: 18)
                .fill(RadialGradient(colors: [tint, tint.opacity(0.16)], center: .center, startRadius: 3, endRadius: 205))
                .opacity(0.18 + level/125).frame(height: 95)
        }
    }

    private var palette: some View {
        Section {
            Picker("Предпросмотр", selection: $onWall) {
                Text("Лампа").tag(false)
                Text("На стене").tag(true)
            }.pickerStyle(.segmented)
            preview
            spectrum
            VStack {
                LabeledContent("Насыщенность", value: "\(Int(saturation*100))%")
                Slider(value: $saturation).tint(tint)
                LabeledContent("Яркость", value: "\(Int(level))%")
                Slider(value: $level, in: 1...100, step: 1).tint(tint)
            }
            Button("Применить ко всей группе", action: apply).disabled(locked)
            HStack {
                Button("Включить") { lights.send([[126,4,4,240,0,1,255,0,239]], label: "Включение") }
                Spacer()
                Button("Выключить") { lights.send([[126,4,4,0,0,0,255,0,239]], label: "Выключение") }
            }.buttonStyle(.bordered).disabled(locked)
            if onWall { wallSettings }
        } header: { Text(onWall ? "Примерный цвет на стене" : "Предпросмотр") }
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
                } footer: { Text(lights.notice) }
                .disabled(lights.busy)
                Section {
                    Toggle("Зеркальная палитра", isOn: $mirror)
                    Toggle("Тестовый профиль OA21", isOn: $enabled).disabled(lights.busy)
                } footer: { Text("Совместимость с OA20 не подтверждена. Сначала проверьте одну лампу. Команда цвета может включить свет.") }
                DisclosureGroup("Журнал Bluetooth") {
                    Text(lights.log.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                    ShareLink(item: lights.log.joined(separator: "\n"))
                }
            }
            .navigationTitle("Luma")
            .preferredColorScheme(.dark)
            .alert("Не удалось сохранить пресеты", isPresented: $storageError) {
                Button("ОК", role: .cancel) {}
            }
        }
    }
}
