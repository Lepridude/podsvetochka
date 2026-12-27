
final class Group {
    let lights: Lights
    let hub: CBCentralManager
    let left = CBPeripheral()
    let right = CBPeripheral()
    let port = CBCharacteristic()
    let other = CBCharacteristic()

    init() {
        Timer.active.removeAll()
        UserDefaults.standard.set([], forKey: "lights.oa20.group.v1")
        Timer.now = 0
        lights = Lights(clock: { Timer.now })
        hub = CBCentralManager.instance!
        lights.centralManagerDidUpdateState(hub)
        lights.scan()
        other.properties = [.writeWithoutResponse]
        add(left, port)
        add(right, other)
        precondition(lights.ready)
    }

    func discover(_ lamp: CBPeripheral) {
        lights.centralManager(hub, didDiscover: lamp, advertisementData: [:], rssi: 0)
    }

    func add(_ lamp: CBPeripheral, _ channel: CBCharacteristic) {
        discover(lamp)
        lamp.state = .connected
        lights.centralManager(hub, didConnect: lamp)
        let service = CBService()
        service.characteristics = [channel]
        lamp.services = [service]
        lights.peripheral(lamp, didDiscoverServices: nil)
        lights.peripheral(lamp, didDiscoverCharacteristicsFor: service, error: nil)
    }

    func acknowledge() {
        lights.peripheral(left, didWriteValueFor: port, error: nil)
    }

    func apply() { lights.send([color, level], label: "Apply") }
}

var failures = 0
func check(_ name: String, _ test: (Group) -> Bool) {
    let passed = test(Group())
    if !passed { failures += 1 }
    print(passed ? "PASS" : "FAIL", name)
}

check("Apply cannot replace queued off during a slider drag") { g in
    g.lights.adjustBrightness(55)
    g.lights.power(false)
    g.apply()
    g.acknowledge()
    Timer.tick(0.05)
    return g.left.sent == [level, off] && g.right.sent == g.left.sent
}
check("Apply cannot wake a lamp while off is being acknowledged") { g in
    g.lights.power(false)
    g.apply()
    g.acknowledge()
    Timer.tick(0.15)
    return !g.lights.busy && g.left.sent == [off] && g.right.sent == [off]
}
check("Drag then On then Apply preserves both explicit commands") { g in
    g.lights.adjustBrightness(55)
    g.lights.power(true)
    g.apply()
    g.acknowledge()
    Timer.tick(0.05)
    guard g.left.sent.last == on else { return false }
    for pause in [0.35, 0.15, 0.15] {
        g.acknowledge()
        Timer.tick(pause)
    }
    return g.left.sent == [level, on, color, level] && g.left.sent == g.right.sent && !g.lights.busy
}
check("Off reaches a writable lamp despite a blocked peer") { g in
    g.right.canSendWriteWithoutResponse = false
    g.lights.adjustBrightness(55)
    g.lights.power(false)
    guard g.left.sent == [off] && g.right.sent.isEmpty else { return false }
    g.acknowledge()
    g.right.canSendWriteWithoutResponse = true
    g.lights.peripheralIsReady(toSendWriteWithoutResponse: g.right)
    g.lights.peripheralIsReady(toSendWriteWithoutResponse: g.right)
    Timer.tick(0.15)
    return g.left.sent == [off] && g.right.sent == [off] && !g.lights.busy
}
check("An unknown unreachable lamp stops blocking the saved group after three attempts") { g in
    let candidate = CBPeripheral()
    g.discover(candidate)
    for attempt in 1...3 {
        candidate.state = .disconnected
        g.lights.centralManager(g.hub, didFailToConnect: candidate, error: nil)
        if attempt < 3 { Timer.tick(3) }
    }
    g.discover(candidate)
    guard g.lights.ready && g.lights.group.count == 2 && candidate.state == .disconnected else { return false }
    g.lights.toggle(candidate)
    return candidate.state == .connecting
}
check("An invalidated channel cannot receive commands until checked again") { g in
    let old = g.left.services!.first!
    g.lights.peripheral(g.left, didModifyServices: [old])
    g.lights.power(true)
    guard !g.lights.ready && g.left.sent.isEmpty else { return false }
    g.add(g.left, CBCharacteristic())
    return g.lights.ready && g.left.sent.isEmpty
}
check("Backgrounding cancels a queued power-on") { g in
    g.lights.adjustBrightness(55)
    g.lights.power(true)
    g.lights.setForeground(false)
    g.acknowledge()
    Timer.tick(0.05)
    g.lights.setForeground(true)
    return g.left.sent == [level] && g.right.sent == [level] && !g.lights.busy
}
check("Saved lamps keep retrying and never replay light commands") { g in
    for _ in 1...4 {
        g.right.state = .disconnected
        g.lights.centralManager(g.hub, didDisconnectPeripheral: g.right, error: nil)
        guard !g.lights.ready && g.lights.group.count == 2 else { return false }
        Timer.tick(3)
    }
    g.add(g.right, g.other)
    return g.lights.ready && g.right.sent.isEmpty && g.left.sent.isEmpty
}
check("An ACK timeout still allows off on the responsive lamp") { g in
    g.lights.power(true)
    g.lights.power(false)
    Timer.tick(4)
    Timer.tick(0.15)
    return g.right.sent == [on, off] && g.left.sent == [on] && !g.lights.busy && !g.lights.ready
}
check("A blocked off times out without replaying on or color") { g in
    g.right.canSendWriteWithoutResponse = false
    g.lights.power(false)
    g.acknowledge()
    Timer.tick(4)
    g.right.canSendWriteWithoutResponse = true
    g.lights.peripheralIsReady(toSendWriteWithoutResponse: g.right)
    return g.left.sent == [off] && g.right.sent.isEmpty && !g.lights.busy && g.lights.progress.contains("Сбой")
}
check("Backgrounding midway through Apply drops the second frame") { g in
    g.apply()
    g.lights.setForeground(false)
    g.lights.setForeground(true)
    g.acknowledge()
    return !g.lights.busy && g.left.sent == [color] && g.right.sent == [color]
}
check("Late ACK during a disconnection cannot complete the subsequent off") { g in
    g.lights.power(true)
    g.lights.power(false)
    g.right.state = .disconnected
    g.lights.centralManager(g.hub, didDisconnectPeripheral: g.right, error: nil)
    guard g.left.sent == [on] else { return false }
    g.acknowledge()
    guard g.left.sent == [on, off] && g.lights.busy else { return false }
    g.acknowledge()
    Timer.tick(0.15)
    return !g.lights.busy
}
check("Stale service callbacks are ignored during rediscovery") { g in
    let stale = g.left.services!.first!
    g.left.services = []
    g.lights.peripheral(g.left, didModifyServices: [stale])
    g.lights.peripheral(g.left, didDiscoverCharacteristicsFor: stale, error: nil)
    return !g.lights.ready && g.left.sent.isEmpty
}
check("A new slider event after group expansion reaches all three lamps") { g in
    g.lights.adjustBrightness(12)
    let extra = CBPeripheral()
    g.add(extra, g.other)
    g.lights.adjustBrightness(55)
    g.acknowledge()
    Timer.tick(0.05)
    return extra.sent == [level] && g.left.sent.last == level && g.right.sent.last == level
}
check("A newly selected group never receives an old frame") { g in
    g.lights.adjustBrightness(12)
    g.lights.adjustBrightness(55)
    let extra = CBPeripheral()
    g.add(extra, g.other)
    g.acknowledge()
    Timer.tick(0.05)
    return extra.sent.isEmpty && g.left.sent.count == 1 && g.right.sent.count == 1 && !g.lights.busy
}
check("Explicit on can override off and is followed by the latest Apply only") { g in
    g.lights.power(false)
    g.lights.power(true)
    for _ in 1...50 { g.apply() }
    for pause in [0.15, 0.35, 0.15, 0.15] {
        g.acknowledge()
        Timer.tick(pause)
    }
    return g.left.sent == [off, on, color, level] && g.right.sent == g.left.sent && !g.lights.busy
}
check("Invalid brightness values produce no writes") { g in
    for value: UInt8 in [0, 101, 255] { g.lights.adjustBrightness(value) }
    return g.left.sent.isEmpty && g.right.sent.isEmpty && !g.lights.busy
}
check("A stale queued color does not hide a new brightness change after a join") { g in
    g.lights.adjustBrightness(12)
    g.lights.adjustColor([10, 0, 0])
    let extra = CBPeripheral()
    g.add(extra, g.other)
    g.lights.adjustBrightness(55)
    g.acknowledge()
    Timer.tick(0.05)
    return extra.sent == [level] && g.left.sent.last == level && g.right.sent.last == level
}
check("An ACK timeout retries a saved lamp even if the disconnect callback never arrives") { g in
    g.lights.power(true)
    Timer.tick(4)
    Timer.tick(3)
    return g.left.state == .connecting && g.left.sent == [on] && !g.lights.ready
}
check("A saved preset survives alongside invalid and duplicate records") { _ in
    let valid = Preset(id: UUID(), name: "Вечер", hue: 0.5, saturation: 1, level: 1)
    let invalid = Preset(id: UUID(), name: "Invalid", hue: 0, saturation: 1, level: 300)
    let invalidHue = Preset(id: UUID(), name: "Invalid", hue: -1, saturation: 1, level: 2)
    guard let data = try? JSONEncoder().encode([invalid, valid, invalidHue, valid]) else { return false }
    let presets = Preset.visible(in: data)
    return presets.count == 1 && presets.first?.id == valid.id && presets.first?.name == "Вечер"
        && Preset.visible(in: Data("broken".utf8)).isEmpty
}
check("Stop ignores late discoveries and foreground events without dropping the group") { g in
    let other = CBPeripheral()
    let count = g.hub.scans
    g.lights.scan()
    g.discover(other)
    g.lights.setForeground(false)
    g.lights.setForeground(true)
    g.discover(other)
    return g.lights.ready && g.hub.scans == count && !g.hub.isScanning &&
        other.state == .disconnected && g.lights.devices.count == 2
}
check("Recovering an active link after background does not discover new lamps") { g in
    let count = g.hub.scans
    g.lights.setForeground(false)
    g.right.state = .disconnected
    g.lights.centralManager(g.hub, didDisconnectPeripheral: g.right, error: nil)
    Timer.tick(3)
    guard g.right.state == .disconnected else { return false }
    g.lights.setForeground(true)
    return g.right.state == .connecting && !g.hub.isScanning && g.hub.scans == count
}
