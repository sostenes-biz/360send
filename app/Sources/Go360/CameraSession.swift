import Foundation
import Network

/// Sessão de controle TCP (porta 6666). O servidor de arquivos da câmera
/// (HTTP, porta 80) só responde enquanto esta sessão está aberta.
///
/// Os métodos públicos são bloqueantes: chame-os fora da thread principal.
final class CameraSession {
    static let host = "192.168.42.1"
    static let port: UInt16 = 6666

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "go360.session")
    private let lock = NSLock()

    private var buffer = [UInt8]()
    private var seq: UInt32 = 0
    private var waiters = [UInt32: Waiter]()
    private var keepaliveTimer: DispatchSourceTimer?

    private let readySem = DispatchSemaphore(value: 0)
    private var readySignaled = false
    private var readyError: String?

    private let syncSem = DispatchSemaphore(value: 0)
    private var synced = false

    let authSem = DispatchSemaphore(value: 0)
    private var failureText: String?
    private var closed = false

    var log: (String) -> Void = { _ in }

    init() {
        connection = NWConnection(
            host: NWEndpoint.Host(CameraSession.host),
            port: NWEndpoint.Port(rawValue: CameraSession.port)!,
            using: .tcp
        )
    }

    var alive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failureText == nil && !closed
    }

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return failureText
    }

    // MARK: abrir e fechar

    func open() throws {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.signalReady(nil)
            case .failed(let error):
                self.fail("conexão falhou: \(error.localizedDescription)")
                self.signalReady(error.localizedDescription)
            case .waiting(let error):
                self.signalReady(error.localizedDescription)
            case .cancelled:
                self.signalReady("conexão cancelada")
            default:
                break
            }
        }
        connection.start(queue: queue)

        if readySem.wait(timeout: .now() + 6) == .timedOut {
            close()
            throw CameraError("Não alcancei a câmera. O Mac está na rede “GO 3S ….OSC”?")
        }
        if let error = readyError {
            close()
            throw CameraError("Não alcancei a câmera (\(error)). O Mac está na rede “GO 3S ….OSC”?")
        }

        receiveLoop()
        send(Proto.sync)
        if syncSem.wait(timeout: .now() + 6) == .timedOut {
            send(Proto.keepalive)
            send(Proto.sync)
            if syncSem.wait(timeout: .now() + 4) == .timedOut {
                close()
                throw CameraError("A câmera aceitou a conexão mas não respondeu. Tire o cabo USB, feche o app do iPhone e reinicie câmera e Pod (botão por 7 s).")
            }
        }
        startKeepalive()
    }

    func close() {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        if already { return }
        queue.async {
            self.keepaliveTimer?.cancel()
            self.keepaliveTimer = nil
            self.connection.cancel()
        }
    }

    private func signalReady(_ error: String?) {
        lock.lock()
        let already = readySignaled
        readySignaled = true
        if !already { readyError = error }
        lock.unlock()
        if !already { readySem.signal() }
    }

    private func fail(_ text: String) {
        lock.lock()
        let first = failureText == nil && !closed
        if failureText == nil { failureText = text }
        lock.unlock()
        if first { log("Sessão: \(text)") }
    }

    private func startKeepalive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.send(Proto.keepalive)
        }
        timer.resume()
        queue.async { self.keepaliveTimer = timer }
    }

    // MARK: envio e recepção

    private func send(_ payload: [UInt8]) {
        let data = Data(Proto.frame(payload))
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error = error {
                self?.fail("envio falhou: \(error.localizedDescription)")
            }
        })
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.drain()
            }
            if let error = error {
                self.fail("recepção falhou: \(error.localizedDescription)")
                return
            }
            if isComplete {
                self.fail("a câmera fechou a sessão")
                return
            }
            self.receiveLoop()
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let length = Int(buffer[0]) | (Int(buffer[1]) << 8) | (Int(buffer[2]) << 16) | (Int(buffer[3]) << 24)
            if length < 4 || length > 64 * 1024 * 1024 {
                buffer.removeFirst()
                continue
            }
            if buffer.count < length { break }
            let payload = Array(buffer[4..<length])
            buffer.removeFirst(length)
            handle(payload)
        }
    }

    private func handle(_ payload: [UInt8]) {
        if Proto.isSync(payload) {
            if !synced {
                synced = true
                syncSem.signal()
            }
            return
        }
        guard let message = Proto.parse(payload) else { return }
        lock.lock()
        let waiter = waiters.removeValue(forKey: message.seq)
        lock.unlock()
        if let waiter = waiter {
            waiter.message = message
            waiter.sem.signal()
        } else if message.code == Proto.notifyAuthorizationResult {
            authSem.signal()
        }
    }

    // MARK: comandos

    func command(_ code: UInt16, _ body: [UInt8] = [], timeout: TimeInterval = 8) -> CameraMessage? {
        let waiter = Waiter()
        lock.lock()
        seq += 1
        let mySeq = seq
        waiters[mySeq] = waiter
        lock.unlock()

        send(Proto.message(code: code, seq: mySeq, body: body))
        if waiter.sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            waiters[mySeq] = nil
            lock.unlock()
            return nil
        }
        return waiter.message
    }

    /// Caminhos de todos os arquivos (ex.: /DCIM/Camera01/VID_….mp4).
    func listFiles() throws -> [String] {
        var uris = [String]()
        var start = 0
        while true {
            let body = Proto.fieldVarint(1, 2) + Proto.fieldVarint(2, UInt64(start)) + Proto.fieldVarint(3, 100)
            guard let response = command(Proto.cmdGetFileList, body, timeout: 25), response.code == 200 else {
                throw CameraError("A câmera não devolveu a lista de arquivos.")
            }
            var page = [String]()
            var total: Int?
            for field in Proto.decode(response.body) {
                if field.number == 1 && field.wire == 2 {
                    page.append(field.string)
                } else if field.number == 2 && field.wire == 0 {
                    total = Int(truncatingIfNeeded: field.varint)
                }
            }
            uris.append(contentsOf: page)
            start += page.count
            if page.isEmpty { break }
            if let total = total, start >= total { break }
        }
        return uris
    }

    /// 0 = autorizado, 1 = não autorizado, 2 = ocupado, nil = sem resposta.
    func authorizationStatus(id: String) -> Int? {
        guard let response = command(Proto.cmdCheckAuthorization, Proto.fieldString(1, id), timeout: 6),
              response.code == 200 else { return nil }
        return Int(truncatingIfNeeded: Proto.firstVarint(response.body, field: 1) ?? 0)
    }

    /// Garante a autorização deste Mac; `prompt` é chamado quando o usuário
    /// precisa confirmar na tela do Action Pod.
    func ensureAuthorized(id: String, prompt: () -> Void) throws {
        if authorizationStatus(id: id) == 0 { return }
        _ = command(Proto.cmdRequestAuthorization, [], timeout: 6)
        prompt()
        _ = authSem.wait(timeout: .now() + 45)
        if authorizationStatus(id: id) != 0 {
            throw CameraError("A câmera não autorizou este Mac. Clique em Conectar de novo e confirme na tela do Pod.")
        }
    }

    /// SSID e senha do Wi-Fi da câmera (opção WIFI_INFO).
    func wifiInfo() -> (ssid: String, password: String)? {
        guard let response = command(Proto.cmdGetOptions, Proto.fieldBytes(1, [Proto.optionWifiInfo]), timeout: 6),
              response.code == 200 else { return nil }
        return WiFiInfoParser.parse(response.body)
    }
}

enum WiFiInfoParser {
    /// GetOptionsResp { value(2): Options { wifi_info(36): { ssid(1), password(2) } } }
    static func parse(_ body: [UInt8]) -> (ssid: String, password: String)? {
        for outer in Proto.decode(body) where outer.number == 2 && outer.wire == 2 {
            for option in Proto.decode(outer.bytes) where option.number == 36 && option.wire == 2 {
                var ssid = ""
                var password = ""
                for field in Proto.decode(option.bytes) where field.wire == 2 {
                    if field.number == 1 { ssid = field.string }
                    if field.number == 2 { password = field.string }
                }
                if !ssid.isEmpty { return (ssid, password) }
            }
        }
        return nil
    }
}

enum TCPProbe {
    /// Verdadeiro se a porta aceitar conexão dentro do prazo.
    static func reachable(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        let done = Box(false)
        let ok = Box(false)
        connection.stateUpdateHandler = { state in
            var finish = false
            switch state {
            case .ready:
                lock.lock()
                ok.value = true
                lock.unlock()
                finish = true
            case .failed, .waiting, .cancelled:
                finish = true
            default:
                break
            }
            if finish {
                lock.lock()
                let already = done.value
                done.value = true
                lock.unlock()
                if !already { sem.signal() }
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        _ = sem.wait(timeout: .now() + timeout)
        connection.stateUpdateHandler = nil
        connection.cancel()
        lock.lock()
        let result = ok.value
        lock.unlock()
        return result
    }
}
