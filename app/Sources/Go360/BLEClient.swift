import Foundation
import CoreBluetooth

/// Cliente Bluetooth LE para a GO 3S (formato Go2BlePacket).
///
/// Envelope: [0xFF, tipo, subtipo, tamanho LE16] + dados + CRC16/MODBUS.
/// Os dados de um comando têm o mesmo formato do canal TCP 6666.
/// Formato documentado pelo projeto aberto insta360ctl (verificado na GO 3;
/// na GO 3S ainda é experimental).
///
/// Os métodos públicos são bloqueantes: chame-os fora da thread principal.
final class BLEClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let writeUUID = CBUUID(string: "BE81")
    private static let fallbackWriteUUIDs = [CBUUID(string: "AE01"), CBUUID(string: "B001")]
    private static let notifyUUIDs = [
        CBUUID(string: "BE82"), CBUUID(string: "B002"), CBUUID(string: "B003"),
        CBUUID(string: "B004"), CBUUID(string: "AE02")
    ]

    private let queue = DispatchQueue(label: "go360.ble")
    private let lock = NSLock()
    private let log: (String) -> Void

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var allChars = [CBCharacteristic]()
    private var pendingServices = 0
    private var buffers = [CBUUID: [UInt8]]()
    private var loggedNames = Set<String>()

    private let readySem = DispatchSemaphore(value: 0)
    private var readySignaled = false
    private var readyError: String?

    private var seq: UInt8 = 0
    private var waiters = [UInt8: Waiter]()
    let authSem = DispatchSemaphore(value: 0)

    private let syncSem = DispatchSemaphore(value: 0)
    private var gotSync = false
    private var loggedNotifications = Set<UInt16>()

    private var name = ""

    init(log: @escaping (String) -> Void) {
        self.log = log
        super.init()
    }

    // MARK: API bloqueante

    /// Procura uma câmera "GO 3…", conecta e prepara as características.
    /// Devolve o nome anunciado (ex.: "GO 3S 67S9CM").
    func connect(timeout: TimeInterval) throws -> String {
        queue.async {
            self.central = CBCentralManager(delegate: self, queue: self.queue)
        }
        if readySem.wait(timeout: .now() + timeout) == .timedOut {
            disconnect()
            throw CameraError("Não encontrei a câmera por Bluetooth em \(Int(timeout)) s. Ela está ligada e perto do Mac?")
        }
        lock.lock()
        let error = readyError
        let found = name
        lock.unlock()
        if let error = error {
            disconnect()
            throw CameraError(error)
        }
        Thread.sleep(forTimeInterval: 0.8)
        return found
    }

    func command(_ code: UInt16, _ body: [UInt8] = [], timeout: TimeInterval = 8) -> CameraMessage? {
        let waiter = Waiter()
        lock.lock()
        seq = seq >= 254 ? 1 : seq + 1
        let mySeq = seq
        waiters[mySeq] = waiter
        lock.unlock()

        let inner = Proto.frame(Proto.message(code: code, seq: UInt32(mySeq), body: body))
        write(Proto.blePacket(type: 0x07, subtype: 0x40, data: inner))

        if waiter.sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            waiters[mySeq] = nil
            lock.unlock()
            return nil
        }
        return waiter.message
    }

    /// Espera a câmera iniciar a sincronização (sinal de que está acordada
    /// e pronta para comandos). Devolve falso se o prazo acabar.
    func waitForSync(timeout: TimeInterval) -> Bool {
        lock.lock()
        let already = gotSync
        lock.unlock()
        if already { return true }
        if syncSem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            let late = gotSync
            lock.unlock()
            return late
        }
        return true
    }

    /// Pacote simplificado de "despertar" (FF 0C 02 + id), usado quando a
    /// câmera está dormindo e não responde ao protocolo completo.
    func sendWakeUp(id: String) {
        write(Proto.blePacket(type: 0x0C, subtype: 0x02, data: Array(id.utf8)))
    }

    func disconnect() {
        queue.async {
            self.central?.stopScan()
            if let peripheral = self.peripheral {
                self.central?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    // MARK: internos

    private func finishReady(_ error: String?) {
        lock.lock()
        let already = readySignaled
        readySignaled = true
        if !already { readyError = error }
        lock.unlock()
        if !already { readySem.signal() }
    }

    private func write(_ packet: [UInt8]) {
        queue.async {
            guard let peripheral = self.peripheral, let characteristic = self.writeChar else {
                self.log("BLE: sem característica de escrita")
                return
            }
            let type: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
            let chunk = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
            self.log("BLE → \(Proto.hex(packet, limit: 21))")
            var offset = 0
            while offset < packet.count {
                let end = min(packet.count, offset + chunk)
                peripheral.writeValue(Data(packet[offset..<end]), for: characteristic, type: type)
                offset = end
            }
        }
    }

    private func isCamera(_ candidate: String) -> Bool {
        return candidate.hasPrefix("GO 3")
    }

    private func adopt(_ found: CBPeripheral, named: String, central: CBCentralManager) {
        central.stopScan()
        lock.lock()
        name = named
        lock.unlock()
        peripheral = found
        found.delegate = self
        log("BLE: conectando a \(named)…")
        central.connect(found, options: nil)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            let known = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "BE80")])
            if let existing = known.first(where: { isCamera($0.name ?? "") }) {
                adopt(existing, named: existing.name ?? "GO 3S", central: central)
                return
            }
            log("BLE: procurando a câmera…")
            central.scanForPeripherals(withServices: nil, options: nil)
        case .poweredOff:
            finishReady("O Bluetooth do Mac está desligado.")
        case .unauthorized:
            finishReady("O 360send não tem permissão de Bluetooth. Libere em Ajustes do Sistema → Privacidade e Segurança → Bluetooth.")
        case .unsupported:
            finishReady("Este Mac não tem Bluetooth LE disponível.")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let candidate = advertised ?? peripheral.name ?? ""
        if candidate.isEmpty { return }
        if loggedNames.count < 40 && !loggedNames.contains(candidate) {
            loggedNames.insert(candidate)
            log("BLE: vi “\(candidate)” (sinal \(RSSI))")
        }
        if self.peripheral == nil && isCamera(candidate) {
            adopt(peripheral, named: candidate, central: central)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("BLE: conectado; descobrindo serviços…")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "erro desconhecido"
        finishReady("Falha ao conectar por Bluetooth: \(reason)")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "sem erro"
        log("BLE: desconectado (\(reason))")
        finishReady("A câmera desconectou o Bluetooth antes de ficar pronta.")
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        if services.isEmpty {
            finishReady("A câmera não expôs serviços Bluetooth.")
            return
        }
        pendingServices = services.count
        for service in services {
            log("BLE: serviço \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            allChars.append(characteristic)
            log("BLE:   característica \(characteristic.uuid.uuidString) props=\(characteristic.properties.rawValue)")
            if BLEClient.notifyUUIDs.contains(characteristic.uuid) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
            if characteristic.uuid == BLEClient.writeUUID {
                writeChar = characteristic
            }
        }
        pendingServices -= 1
        if pendingServices > 0 { return }

        if writeChar == nil {
            for uuid in BLEClient.fallbackWriteUUIDs {
                if let match = allChars.first(where: { $0.uuid == uuid }) {
                    writeChar = match
                    break
                }
            }
        }
        if let chosen = writeChar {
            log("BLE: escrevendo em \(chosen.uuid.uuidString)")
            finishReady(nil)
        } else {
            finishReady("Não achei a característica de comando (BE81) na câmera.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("BLE: erro de escrita: \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let bytes = [UInt8](data)

        var buffer = buffers[characteristic.uuid] ?? []
        buffer.append(contentsOf: bytes)
        while buffer.count >= 7 {
            if buffer[0] != 0xFF {
                buffer.removeFirst()
                continue
            }
            let length = Int(buffer[3]) | (Int(buffer[4]) << 8)
            if length > 8192 {
                buffer.removeFirst()
                continue
            }
            let total = length + 7
            if buffer.count < total { break }
            let packet = Array(buffer[0..<total])
            buffer.removeFirst(total)
            handlePacket(packet, length: length)
        }
        buffers[characteristic.uuid] = buffer
    }

    private func handlePacket(_ packet: [UInt8], length: Int) {
        let subtype = packet[2]
        let inner = Array(packet[5..<(5 + length)])
        let expected = Proto.crc16(Array(packet[0..<(5 + length)]))
        let received = UInt16(packet[5 + length]) | (UInt16(packet[6 + length]) << 8)
        if expected != received {
            log("BLE: CRC diferente (seguindo mesmo assim)")
        }

        if subtype == 0x41 {
            log("BLE: câmera pediu sincronização; respondendo")
            write(Proto.blePacket(type: 0x07, subtype: 0x41, data: [UInt8](repeating: 0, count: 7)))
            lock.lock()
            let first = !gotSync
            gotSync = true
            lock.unlock()
            if first { syncSem.signal() }
            return
        }
        if packet[1] == 0x0D {
            log("BLE: câmera confirmou o pacote de despertar")
            return
        }
        guard inner.count >= 16, inner[4] == 0x04, let message = Proto.parse(Array(inner[4...])) else {
            log("BLE: pacote não reconhecido (tipo \(packet[1]), subtipo \(subtype), \(length) bytes)")
            return
        }
        let key = UInt8(message.seq & 0xFF)
        lock.lock()
        let waiter = waiters.removeValue(forKey: key)
        lock.unlock()
        if let waiter = waiter {
            waiter.message = message
            waiter.sem.signal()
        } else {
            if message.code == Proto.notifyAuthorizationResult {
                log("BLE: resultado de autorização recebido")
                authSem.signal()
            } else if !loggedNotifications.contains(message.code) {
                loggedNotifications.insert(message.code)
                log("BLE: notificação \(message.code) (\(message.body.count) bytes; repetições omitidas)")
            }
        }
    }
}
