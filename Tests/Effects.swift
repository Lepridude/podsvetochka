func effectRunning() -> Bool {
    Timer.active.contains { $0.valid && $0.delay == Lights.interval }
}
func finishTick(_ g: Group) {
    g.acknowledge()
    if Timer.active.contains(where: { $0.valid && $0.delay == 0.05 }) { Timer.tick(0.05) }
}

check("All six effects cycle through valid color frames without power or level commands") { g in
    for effect in LightEffect.allCases {
        let initial = effect.sample(time: 0, lamp: 0)
        guard effect.sample(time: 2.5, lamp: 0) != initial else { return false }
        g.lights.startEffect(effect, mirror: false)
        guard g.left.sent.last == Array(initial.packet(mirror: false)) else { return false }
        finishTick(g)
    }
    return g.left.sent.count == 6 && g.right.sent.count == 6 &&
        (g.left.sent + g.right.sent).allSatisfy { $0.count == 9 && $0.prefix(4) == [126, 0, 5, 3] && $0.last == 239 }
}
check("New Year stays synchronized and skips redundant writes during color holds") { g in
    g.lights.startEffect(.newYear, mirror: false)
    finishTick(g)
    for _ in 1...2 { Timer.tick(Lights.interval) }
    guard g.left.sent.count == 1 else { return false }
    for _ in 1...3 { Timer.tick(Lights.interval) }
    return g.left.sent.count == 2 && g.left.sent == g.right.sent && g.left.sent.first != g.left.sent.last
}
check("Garland moves the neighboring color to the first lamp and honors the mirrored channels") { g in
    g.lights.startEffect(.garland, mirror: true)
    let neighbor = g.right.sent.first
    guard neighbor == [126,0,5,3,25,102,236,0,239] && g.left.sent.first != neighbor else { return false }
    finishTick(g)
    g.lights.speed = .fast
    for _ in 1...10 {
        Timer.tick(Lights.interval)
        if g.lights.busy { finishTick(g) }
    }
    return g.left.sent.last == neighbor && g.left.sent.count > 5
}
check("Slow link drops animation ticks and keeps the last five journal entries useful") { g in
    g.lights.startEffect(.aurora, mirror: false)
    let log = g.lights.log
    for _ in 1...8 { Timer.tick(Lights.interval) }
    guard g.left.sent.count == 1 else { return false }
    finishTick(g)
    guard !g.lights.busy && g.left.sent.count == 1 else { return false }
    for _ in 1...6 { Timer.tick(Lights.interval) }
    finishTick(g)
    return g.left.sent.count == 2 && g.lights.log == log
}
check("Stopping an effect leaves the current color without more writes") { g in
    g.lights.startEffect(.fire, mirror: false)
    g.lights.stopEffect()
    finishTick(g)
    return !effectRunning() && g.lights.effect == nil && g.lights.preview.colors.isEmpty && g.left.sent.count == 1
}
check("Brightness works during playback and manual color ends playback") { g in
    g.lights.startEffect(.snow, mirror: true)
    g.lights.adjustBrightness(55)
    finishTick(g)
    guard g.left.sent.last == level && g.lights.effect == .snow else { return false }
    finishTick(g)
    g.lights.adjustColor([200,100,150])
    return g.left.sent.last == color && !effectRunning() && g.lights.effect == nil
}
check("Off always wins over animation, including attempts to start during shutdown") { g in
    g.lights.startEffect(.rainbow, mirror: false)
    g.lights.power(false)
    g.lights.startEffect(.newYear, mirror: false)
    finishTick(g)
    g.acknowledge()
    Timer.tick(0.15)
    return !effectRunning() && g.left.sent.last == off && g.right.sent.last == off && !g.lights.busy
}
check("Backgrounding stops animation, and reopening never restarts it") { g in
    g.lights.startEffect(.aurora, mirror: false)
    g.lights.setForeground(false)
    finishTick(g)
    g.lights.setForeground(true)
    return !effectRunning() && g.lights.effect == nil && g.left.sent.count == 1
}
check("Disconnect and reconnect stop the effect without replay") { g in
    g.lights.startEffect(.garland, mirror: false)
    g.right.state = .disconnected
    g.lights.centralManager(g.hub, didDisconnectPeripheral: g.right, error: nil)
    g.acknowledge()
    Timer.tick(3)
    g.add(g.right, g.other)
    return !effectRunning() && g.lights.ready && g.left.sent.count == 1 && g.right.sent.count == 1
}
check("Newly discovered devices never inherit a running effect") { g in
    g.lights.startEffect(.newYear, mirror: false)
    finishTick(g)
    let extra = CBPeripheral()
    g.add(extra, g.other)
    return g.lights.effect == nil && !effectRunning() && extra.sent.isEmpty
}
check("Blocked capacity cannot replay a frame after Stop") { g in
    g.right.canSendWriteWithoutResponse = false
    g.lights.startEffect(.aurora, mirror: false)
    g.lights.stopEffect()
    g.right.canSendWriteWithoutResponse = true
    g.lights.peripheralIsReady(toSendWriteWithoutResponse: g.right)
    return g.left.sent.isEmpty && g.right.sent.isEmpty && !effectRunning()
}
check("A lost ACK stops animation even after the device resumes") { g in
    g.lights.startEffect(.fire, mirror: true)
    Timer.tick(4)
    return !effectRunning() && !g.lights.busy && g.lights.effect == nil
}

check("Every normal-speed effect crosses the loop without a hard color cut") { g in
    for scene in LightEffect.allCases {
        g.lights.startEffect(scene, mirror: false)
        for _ in 0..<250 {
            if g.lights.busy { finishTick(g) }
            Timer.tick(Lights.interval)
        }
        if g.lights.busy { finishTick(g) }
        for lamp in [g.left, g.right] {
            guard lamp.sent.count > 40 else { return false }
            for (a, b) in zip(lamp.sent, lamp.sent.dropFirst()) {
                let change = (4...6).map { abs(Int(a[$0]) - Int(b[$0])) }.max()!
                guard (4...26).contains(change) else { return false }
            }
            lamp.sent.removeAll()
        }
    }
    return true
}
check("A delayed timer does not jump across the color wheel") { g in
    g.lights.startEffect(.rainbow, mirror: false)
    finishTick(g)
    Timer.now += 1.8
    Timer.tick(Lights.interval)
    return g.lights.preview.colors.first == LightEffect.rainbow.palette.first
}
check("Snowfall independently filters nearly identical packets per lamp") { g in
    g.lights.startEffect(.snow, mirror: false)
    for _ in 1...40 {
        if g.lights.busy { finishTick(g) }
        Timer.tick(Lights.interval)
        if g.left.sent.count != g.right.sent.count { return true }
    }
    return false
}
check("Switching speed keeps the same phase and one repeating clock") { g in
    g.lights.startEffect(.garland, mirror: false)
    for _ in 1...5 {
        if g.lights.busy { finishTick(g) }
        Timer.tick(Lights.interval)
    }
    if g.lights.busy { finishTick(g) }
    g.lights.speed = .slow
    Timer.tick(Lights.interval)
    let timers = Timer.active.filter { $0.delay == Lights.interval }
    return timers.count == 1 && timers[0].repeats &&
        g.lights.preview.colors.first == LightEffect.garland.sample(time: 0.44, lamp: 0)
}
check("A full Bluetooth buffer pauses the effect and times out after four seconds") { g in
    g.right.canSendWriteWithoutResponse = false
    g.lights.startEffect(.snow, mirror: false)
    for _ in 1...49 { Timer.tick(Lights.interval) }
    guard g.lights.effect == .snow else { return false }
    Timer.now += 0.1
    Timer.tick(Lights.interval)
    return !effectRunning() && g.left.sent.isEmpty && g.right.sent.isEmpty
}
check("Changing effects cancels the previous clock") { g in
    for choice in LightEffect.allCases {
        g.lights.startEffect(choice, mirror: true)
        finishTick(g)
    }
    return Timer.active.filter { $0.delay == Lights.interval && $0.valid }.count == 1
}
if failures > 0 { exit(1) }
