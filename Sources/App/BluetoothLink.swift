import Foundation
import CoreBluetooth

/// CoreBluetooth central that speaks FNP/1 to the Flipper "Now Playing" FAP.
/// The Flipper is the GATT server: we write frames (in 20-byte chunks) to RX
/// and receive its frames as indications on TX.
final class BluetoothLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Stage: String { case off, scanning, connecting, discovering, subscribing, handshaking, syncing, ready }

    static let service = CBUUID(string: "8f9a1000-6d8a-4f1b-a6e6-3b4c5d6e7f80")
    static let rxUUID = CBUUID(string: "8f9a1001-6d8a-4f1b-a6e6-3b4c5d6e7f80") // phone → Flipper (write)
    static let txUUID = CBUUID(string: "8f9a1002-6d8a-4f1b-a6e6-3b4c5d6e7f80") // Flipper → phone (indicate)
    private static let knownKey = "fnp.knownPeripheral"

    @Published private(set) var stage: Stage = .off
    @Published private(set) var detail = "Waiting for Bluetooth"
    @Published private(set) var deviceName: String?
    @Published private(set) var log: [String] = []

    /// Runs a Flipper button command and returns an FNP status code.
    var perform: (UInt8) -> UInt8 = { _ in FNP.Status.unsupported }

    private let store: PlaybackStore
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?
    private let parser = FrameStream()
    private var session: UInt32 = 0
    private var nextID: UInt32 = 0
    private var lastPeerID: UInt32 = 0
    private var latestSnapshotID: UInt32 = 0
    private var latestSnapshotSequence: UInt32 = 0
    private var supportsArtwork = false
    private var supportsUnicode = false
    private var ready = false
    private var forgetting = false
    private var commandResults: [UInt32: (Data, Data)] = [:]
    private var outgoing: [Data] = []
    private var active: Data?
    private var offset = 0
    private var writing = false
    private var lastPeer = Date()
    private var heartbeatTimer: Timer?

    init(store: PlaybackStore) {
        self.store = store
        super.init()
        store.changed = { [weak self] meta, art in self?.publish(metadataChanged: meta, artworkChanged: art) }
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "fnp.central",
            CBCentralManagerOptionShowPowerAlertKey: true,
        ])
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.heartbeat() }
    }

    // MARK: status

    private func set(_ stage: Stage, _ detail: String) {
        if self.stage != stage || self.detail != detail {
            self.stage = stage; self.detail = detail
            note(detail)
        }
    }
    private func note(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log.append("\(f.string(from: Date()))  \(line)")
        if log.count > 60 { log.removeFirst(log.count - 60) }
    }

    // MARK: connection lifecycle

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            attach(restored)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            // A restored connection has lost its session state; start a clean one.
            if let p = peripheral, p.state == .connected || p.state == .connecting {
                central.cancelPeripheralConnection(p)
            } else { start() }
        } else {
            set(.off, central.state == .unauthorized ? "Bluetooth permission needed" : "Bluetooth is off")
            resetLink(); peripheral = nil
        }
    }

    private func attach(_ p: CBPeripheral) {
        peripheral = p; p.delegate = self; deviceName = p.name
    }

    private func start() {
        guard central.state == .poweredOn else { return }
        if let p = peripheral {
            set(.connecting, "Waiting for \(p.name ?? "Flipper") — open Now Playing on it")
            central.connect(p); return
        }
        // A pending connect to a known Flipper never times out and works in the background.
        if let saved = UserDefaults.standard.string(forKey: Self.knownKey), let id = UUID(uuidString: saved),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            attach(known)
            set(.connecting, "Waiting for \(known.name ?? "Flipper") — open Now Playing on it")
            central.connect(known); return
        }
        set(.scanning, "Scanning — open Apps › Bluetooth › Now Playing on the Flipper")
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    func forgetFlipper() {
        UserDefaults.standard.removeObject(forKey: Self.knownKey)
        forgetting = true
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        resetLink(); peripheral = nil; deviceName = nil
        forgetting = false
        start()
    }

    func centralManager(_ central: CBCentralManager, didDiscover candidate: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral == nil else { return }
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? candidate.name ?? ""
        guard advertised.contains(Self.service) || name == "NP" else { return }
        central.stopScan()
        attach(candidate)
        set(.connecting, "Connecting to \(candidate.name ?? "Flipper")")
        central.connect(candidate)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.knownKey)
        set(.discovering, "Connected — discovering service")
        p.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        note("Connect failed: \(error?.localizedDescription ?? "unknown")")
        resetLink(); peripheral = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        resetLink()
        guard !forgetting, peripheral == p else { return }
        // Queue an immediate reconnect; iOS completes it whenever the Flipper reappears.
        set(.connecting, "Disconnected — reconnecting")
        central.connect(p)
    }

    private func resetLink() {
        ready = false; supportsArtwork = false; supportsUnicode = false
        rx = nil; tx = nil; session = 0; nextID = 0; lastPeerID = 0
        outgoing.removeAll(); active = nil; offset = 0; writing = false
        commandResults.removeAll(); parser.reset(); store.resetConnection()
    }

    private func reconnect(_ reason: String) {
        note(reason)
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        else { resetLink(); start() }
    }

    // MARK: GATT setup

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svc = p.services?.first(where: { $0.uuid == Self.service }) else {
            reconnect("Now Playing service missing"); return
        }
        p.discoverCharacteristics([Self.rxUUID, Self.txUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        guard error == nil,
              let rx = svc.characteristics?.first(where: { $0.uuid == Self.rxUUID }),
              let tx = svc.characteristics?.first(where: { $0.uuid == Self.txUUID }),
              rx.properties.contains(.write), tx.properties.contains(.indicate) else {
            reconnect("Incompatible characteristics"); return
        }
        self.rx = rx; self.tx = tx
        set(.subscribing, "Subscribing — accept the pairing code on both devices if asked")
        p.setNotifyValue(true, for: tx)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard error == nil, c.uuid == Self.txUUID, c.isNotifying else {
            reconnect("Subscription failed: \(error?.localizedDescription ?? "not notifying")"); return
        }
        session = UInt32.random(in: 1...UInt32.max)
        set(.handshaking, "Handshaking")
        send(FNP.Message.hello, FNP.helloPayload())
    }

    // MARK: sending (one 20-byte write-with-response at a time)

    private func send(_ type: UInt8, _ payload: Data) {
        guard session != 0, nextID < .max else { reconnect("Counter exhausted"); return }
        nextID += 1
        if type == FNP.Message.snapshot { latestSnapshotID = nextID; latestSnapshotSequence = FNP.u32(payload, 8) }
        outgoing.append(Frame(type: type, session: session, id: nextID, payload: payload).encoded())
        pump()
    }

    private func pump() {
        guard !writing, let p = peripheral, let rx else { return }
        if active == nil {
            guard !outgoing.isEmpty else { return }
            active = outgoing.removeFirst(); offset = 0
        }
        guard let frame = active else { return }
        let end = min(offset + FNP.chunk, frame.count)
        writing = true
        p.writeValue(frame.subdata(in: offset..<end), for: rx, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard error == nil, c.uuid == Self.rxUUID, let frame = active else {
            reconnect("Write failed: \(error?.localizedDescription ?? "invalid state")"); return
        }
        writing = false
        offset += min(FNP.chunk, frame.count - offset)
        if offset >= frame.count { active = nil; offset = 0 }
        pump()
    }

    // MARK: receiving

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard error == nil, c.uuid == Self.txUUID, let bytes = c.value else { reconnect("Receive failed"); return }
        for frame in parser.feed(bytes) { receive(frame) }
    }

    private func receive(_ frame: Frame) {
        guard frame.session == session, frame.id != 0 else { reconnect("Session mismatch"); return }
        if frame.type == FNP.Message.command, let cached = commandResults[frame.id] {
            if cached.0 == frame.payload { send(FNP.Message.commandResult, cached.1) } else { reconnect("Command ID reused") }
            return
        }
        guard frame.id > lastPeerID else { reconnect("Out-of-order frame"); return }
        lastPeerID = frame.id; lastPeer = Date()

        switch frame.type {
        case FNP.Message.helloAck:
            let v = frame.payload.count == 12 ? FNP.byte(frame.payload, 0) : 0
            guard stage == .handshaking, (1...3).contains(v), FNP.byte(frame.payload, 1) == 0 else {
                reconnect("HELLO rejected"); return
            }
            supportsUnicode = v == 3
            supportsArtwork = v >= 2
            set(.syncing, "Syncing (protocol v\(v))")
            snapshot()
        case FNP.Message.snapshotApplied:
            guard frame.payload.count == 8 else { reconnect("Bad snapshot ACK"); return }
            if FNP.u32(frame.payload, 0) == latestSnapshotID && FNP.u32(frame.payload, 4) == latestSnapshotSequence {
                ready = true
                set(.ready, "Connected to \(deviceName ?? "Flipper")")
                sendArtwork()
            }
        case FNP.Message.command: command(frame)
        case FNP.Message.requestSnapshot: snapshot()
        case FNP.Message.pong: break
        case FNP.Message.error, FNP.Message.bye: reconnect("Flipper closed the session")
        default: reconnect("Unexpected frame type \(frame.type)")
        }
    }

    private func snapshot() {
        guard stage == .syncing || stage == .ready else { return }
        ready = false
        send(FNP.Message.snapshot, store.payload(snapshot: true, unicode: supportsUnicode))
    }

    private func publish(metadataChanged: Bool, artworkChanged: Bool) {
        guard stage == .ready else { return }
        if metadataChanged { snapshot() } // artwork follows the SNAPSHOT_APPLIED ack
        else {
            send(FNP.Message.state, store.payload(snapshot: false, unicode: supportsUnicode))
            if artworkChanged { sendArtwork() }
        }
    }

    private func sendArtwork() {
        guard supportsArtwork, store.current != nil else { return }
        send(FNP.Message.artwork, store.artworkPayload())
    }

    private func command(_ frame: Frame) {
        guard frame.payload.count == 12 else { reconnect("Bad command"); return }
        let target = FNP.u32(frame.payload, 0), action = FNP.byte(frame.payload, 8)
        let status: UInt8
        if !ready { status = FNP.Status.notReady }
        else if store.current == nil { status = FNP.Status.noPlayer }
        else if target != store.epoch { status = FNP.Status.staleEpoch }
        else if !(1...5).contains(action) { status = FNP.Status.unsupported }
        else { status = perform(action) }
        let response = FNP.commandResultPayload(commandID: frame.id, status: status,
                                                epoch: store.current == nil ? 0 : store.epoch)
        commandResults[frame.id] = (frame.payload, response)
        if commandResults.count > 32, let oldest = commandResults.keys.min() { commandResults.removeValue(forKey: oldest) }
        send(FNP.Message.commandResult, response)
    }

    /// The Flipper drops the session after 35 s of silence, so ping + resend state every 15 s.
    private func heartbeat() {
        guard stage == .ready else { return }
        if Date().timeIntervalSince(lastPeer) > 35 { reconnect("Flipper stopped answering"); return }
        var cookie = Data(); FNP.put32(UInt32.random(in: 0...UInt32.max), &cookie)
        send(FNP.Message.ping, cookie)
        send(FNP.Message.state, store.payload(snapshot: false, unicode: supportsUnicode))
    }
}
