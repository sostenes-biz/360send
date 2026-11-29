import Foundation
import AppKit
import SwiftUI

struct RemoteFile: Identifiable {
    enum Kind { case video, photo, preview }
    enum Status { case remote, onMac, downloading, done, failed }

    let uri: String
    let name: String
    let kind: Kind
    let day: String
    let time: String
    let date: Date?
    var status: Status = .remote
    var detail: String = ""

    var id: String { uri }

    private static let stamp = try? NSRegularExpression(pattern: "(\\d{4})(\\d{2})(\\d{2})_(\\d{2})(\\d{2})(\\d{2})")

    init(uri: String) {
        self.uri = uri
        let fileName = uri.split(separator: "/").last.map(String.init) ?? uri
        self.name = fileName
        let lower = fileName.lowercased()
        if lower.hasSuffix(".mp4") {
            kind = .video
        } else if lower.hasSuffix(".lrv") {
            kind = .preview
        } else {
            kind = .photo
        }

        var parsedDay = "Sem data"
        var parsedTime = ""
        var parsedDate: Date?
        let range = NSRange(fileName.startIndex..<fileName.endIndex, in: fileName)
        if let regex = RemoteFile.stamp, let match = regex.firstMatch(in: fileName, range: range), match.numberOfRanges == 7 {
            var parts = [Int]()
            for index in 1...6 {
                if let r = Range(match.range(at: index), in: fileName), let value = Int(fileName[r]) {
                    parts.append(value)
                }
            }
            if parts.count == 6 {
                parsedDay = String(format: "%04d-%02d-%02d", parts[0], parts[1], parts[2])
                parsedTime = String(format: "%02d:%02d:%02d", parts[3], parts[4], parts[5])
                var components = DateComponents()
                components.year = parts[0]
                components.month = parts[1]
                components.day = parts[2]
                components.hour = parts[3]
                components.minute = parts[4]
                components.second = parts[5]
                parsedDate = Calendar.current.date(from: components)
            }
        }
        day = parsedDay
        time = parsedTime
        date = parsedDate
    }
}

enum ConnectionStage: Int {
    case idle = 0
    case bluetooth = 1
    case wifi = 2
    case session = 3
    case listing = 4
    case ready = 5
}

final class AppModel: ObservableObject {
    @Published var status = "Ligue o Action Pod com a câmera dentro e clique em Conectar."
    @Published var stage: ConnectionStage = .idle
    @Published var usedBluetooth = false
    @Published var overallFraction: Double = 0
    @Published var overallText = ""
    @Published var update: UpdateInfo?
    @Published var updateMessage = ""
    @Published var updating = false
    @Published var busy = false
    @Published var connected = false
    @Published var importing = false
    @Published var files: [RemoteFile] = []
    @Published var selected: Set<String> = []
    @Published var includePreviews = false
    @Published var destinationPath: String
    @Published var fileFraction: Double = 0
    @Published var progressText = ""
    @Published var logText = ""

    private let worker = DispatchQueue(label: "go360.worker")
    private let flagLock = NSLock()
    private var cancelRequested = false
    private var session: CameraSession?
    private var ble: BLEClient?
    private var logLines = [String]()
    private let logFile: URL
    private let clientID: String

    init() {
        let defaults = UserDefaults.standard
        let home = FileManager.default.homeDirectoryForCurrentUser
        destinationPath = defaults.string(forKey: "destination") ?? home.appendingPathComponent("Movies/GO3S").path
        if let saved = defaults.string(forKey: "clientID"), !saved.isEmpty {
            clientID = saved
        } else {
            let fresh = UUID().uuidString
            defaults.set(fresh, forKey: "clientID")
            clientID = fresh
        }
        let logs = home.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        logFile = logs.appendingPathComponent("360send.log")
    }

    // MARK: dados para a interface

    var visibleFiles: [RemoteFile] {
        return files.filter { includePreviews || $0.kind != .preview }
    }

    var days: [String] {
        var seen = Set<String>()
        var out = [String]()
        for file in visibleFiles where !seen.contains(file.day) {
            seen.insert(file.day)
            out.append(file.day)
        }
        return out
    }

    func filesOn(_ day: String) -> [RemoteFile] {
        return visibleFiles.filter { $0.day == day }
    }

    var selectedCount: Int {
        return visibleFiles.filter { selected.contains($0.id) }.count
    }

    var videoCount: Int {
        return files.filter { $0.kind == .video }.count
    }

    var photoCount: Int {
        return files.filter { $0.kind == .photo }.count
    }

    var newCount: Int {
        return visibleFiles.filter { $0.status == .remote || $0.status == .failed }.count
    }

    var appVersion: String {
        return Updater.currentVersion
    }

    private func setStage(_ value: ConnectionStage) {
        DispatchQueue.main.async { self.stage = value }
    }

    // MARK: atualização do app

    func checkForUpdates(userInitiated: Bool) {
        if updating { return }
        if userInitiated { updateMessage = "Checando atualizações…" }
        DispatchQueue.global(qos: .utility).async {
            do {
                let info = try Updater.fetchLatest()
                DispatchQueue.main.async {
                    self.update = info
                    if info != nil {
                        self.updateMessage = ""
                    } else if userInitiated {
                        self.updateMessage = "Você já está na versão mais recente (\(Updater.currentVersion))."
                    }
                }
            } catch {
                let message = (error as? CameraError)?.message ?? error.localizedDescription
                self.log("Atualização: \(message)")
                if userInitiated {
                    DispatchQueue.main.async { self.updateMessage = message }
                }
            }
        }
    }

    func installUpdate() {
        guard let info = update, !updating, !importing else { return }
        updating = true
        updateMessage = "Baixando a versão \(info.version)…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Updater.install(info) { text in
                    DispatchQueue.main.async { self.updateMessage = text }
                }
                self.log("Atualização \(info.version) baixada; reiniciando")
                DispatchQueue.main.async {
                    self.closeSession()
                    NSApp.terminate(nil)
                }
            } catch {
                let message = (error as? CameraError)?.message ?? error.localizedDescription
                self.log("Atualização falhou: \(message)")
                DispatchQueue.main.async {
                    self.updating = false
                    self.updateMessage = message
                }
            }
        }
    }

    func dismissUpdateMessage() {
        updateMessage = ""
    }

    func isSelected(_ file: RemoteFile) -> Bool {
        return selected.contains(file.id)
    }

    func setSelected(_ file: RemoteFile, _ on: Bool) {
        if on {
            selected.insert(file.id)
        } else {
            selected.remove(file.id)
        }
    }

    func select(day: String, on: Bool) {
        for file in filesOn(day) {
            if on {
                selected.insert(file.id)
            } else {
                selected.remove(file.id)
            }
        }
    }

    func selectNew() {
        selected = Set(visibleFiles.filter { $0.status == .remote || $0.status == .failed }.map { $0.id })
    }

    func selectNone() {
        selected = []
    }

    // MARK: registro

    func log(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "\(formatter.string(from: Date())) \(text)"
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logFile) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: logFile)
            }
        }
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 400 {
                self.logLines.removeFirst(self.logLines.count - 400)
            }
            self.logText = self.logLines.joined(separator: "\n")
        }
    }

    func copyLog() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logText, forType: .string)
    }

    private func setStatus(_ text: String) {
        log(text)
        DispatchQueue.main.async { self.status = text }
    }

    private func ui(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    // MARK: destino

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Escolher"
        if panel.runModal() == .OK, let url = panel.url {
            destinationPath = url.path
            UserDefaults.standard.set(url.path, forKey: "destination")
            refreshLocalStatus()
        }
    }

    func openDestination() {
        let url = URL(fileURLWithPath: destinationPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func refreshLocalStatus() {
        let directory = URL(fileURLWithPath: destinationPath, isDirectory: true)
        for index in files.indices {
            let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent(files[index].name).path)
            if exists {
                files[index].status = .onMac
                files[index].detail = "já no Mac"
            } else if files[index].status == .onMac {
                files[index].status = .remote
                files[index].detail = ""
            }
        }
        selectNew()
    }

    // MARK: conectar

    func connect() {
        if busy { return }
        busy = true
        worker.async { self.connectFlow() }
    }

    private func closeSession() {
        session?.close()
        session = nil
        ble?.disconnect()
        ble = nil
    }

    private func connectFlow() {
        defer { ui { self.busy = false } }
        closeSession()
        ui {
            self.connected = false
            self.usedBluetooth = false
        }
        do {
            setStage(.session)
            setStatus("Procurando a câmera na rede Wi-Fi atual…")
            if !TCPProbe.reachable(host: CameraSession.host, port: CameraSession.port, timeout: 2.5) {
                ui { self.usedBluetooth = true }
                setStage(.bluetooth)
                setStatus("Procurando a câmera por Bluetooth…")
                let credentials = wakeByBluetooth()
                setStage(.wifi)
                try joinCameraWiFi(credentials)
            }

            setStage(.session)
            setStatus("Abrindo sessão com a câmera…")
            let newSession = CameraSession()
            newSession.log = { [weak self] text in self?.log(text) }
            try newSession.open()
            session = newSession

            try newSession.ensureAuthorized(id: clientID) {
                self.setStatus("Confirme na tela do Action Pod para autorizar este Mac…")
            }

            if let info = newSession.wifiInfo() {
                UserDefaults.standard.set(info.ssid, forKey: "cameraSSID")
                log("Wi-Fi da câmera: \(info.ssid)")
            }

            setStage(.listing)
            setStatus("Lendo a lista de arquivos…")
            let uris = try newSession.listFiles()
            let directory = URL(fileURLWithPath: destinationPath, isDirectory: true)
            var list = [RemoteFile]()
            for uri in uris {
                var file = RemoteFile(uri: uri)
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent(file.name).path) {
                    file.status = .onMac
                    file.detail = "já no Mac"
                }
                list.append(file)
            }
            let videos = list.filter { $0.kind == .video }.count
            let photos = list.filter { $0.kind == .photo }.count
            let fresh = list.filter { $0.kind != .preview && $0.status == .remote }.count
            log("Lista: \(videos) vídeos, \(photos) fotos, \(fresh) novos")
            ui {
                self.files = list
                self.selectNew()
                self.connected = true
                self.stage = .ready
                self.status = "\(videos) vídeos e \(photos) fotos na câmera, \(fresh) ainda não importados."
            }
        } catch {
            closeSession()
            let message = (error as? CameraError)?.message ?? error.localizedDescription
            log("ERRO: \(message)")
            ui {
                self.status = message
                self.stage = .idle
            }
        }
    }

    /// Tenta acordar a câmera e ligar o Wi-Fi dela por Bluetooth.
    /// Devolve o SSID (e a senha, se a câmera informar). Experimental na GO 3S.
    private func wakeByBluetooth() -> (ssid: String, password: String?)? {
        let client = BLEClient(log: { [weak self] text in self?.log(text) })
        ble = client
        let name: String
        do {
            name = try client.connect(timeout: 25)
        } catch {
            let message = (error as? CameraError)?.message ?? error.localizedDescription
            log("Bluetooth: \(message)")
            return nil
        }
        log("Bluetooth conectado a \(name)")
        var result: (ssid: String, password: String?) = (name + ".OSC", nil)

        // Câmera acordada inicia a sincronização logo após a conexão. Se ela
        // não vier, a câmera está dormindo: manda o pacote de despertar e
        // espera o boot (medido na GO 3S: cerca de 70 s).
        if !client.waitForSync(timeout: 4) {
            setStatus("A câmera está dormindo. Acordando por Bluetooth (pode levar pouco mais de 1 minuto)…")
            client.sendWakeUp(id: clientID)
            if !client.waitForSync(timeout: 110) {
                log("Bluetooth: a câmera não iniciou a sincronização em 110 s")
            }
        }

        let check = client.command(Proto.cmdCheckAuthorization, Proto.fieldString(1, clientID), timeout: 12)
        if let check = check {
            let authStatus = Proto.firstVarint(check.body, field: 1) ?? 0
            log("Bluetooth: autorização código \(check.code), estado \(authStatus)")
            if check.code == 200 && authStatus != 0 {
                setStatus("Confirme na tela do Action Pod para autorizar este Mac…")
                let request = client.command(Proto.cmdRequestAuthorization, [], timeout: 6)
                let requestCode = request?.code ?? 0
                log("Bluetooth: pedido de autorização código \(requestCode)")
                _ = client.authSem.wait(timeout: .now() + 45)
                setStatus("Ligando o Wi-Fi da câmera…")
            }
        } else {
            log("Bluetooth: a câmera não respondeu ao protocolo")
        }

        let open = client.command(Proto.cmdOpenCameraWifi, [], timeout: 12)
        let openCode = open?.code ?? 0
        log("Bluetooth: ligar Wi-Fi código \(openCode)")

        if let options = client.command(Proto.cmdGetOptions, Proto.fieldBytes(1, [Proto.optionWifiInfo]), timeout: 12) {
            log("Bluetooth: dados do Wi-Fi código \(options.code)")
            if options.code == 200, let info = WiFiInfoParser.parse(options.body) {
                result = (info.ssid, info.password.isEmpty ? nil : info.password)
                let gotPassword = info.password.isEmpty ? "não" : "sim"
                log("Bluetooth: rede \(info.ssid), senha recebida: \(gotPassword)")
            }
        }
        return result
    }

    private func joinCameraWiFi(_ credentials: (ssid: String, password: String?)?) throws {
        let saved = UserDefaults.standard.string(forKey: "cameraSSID")
        guard let ssid = credentials?.ssid ?? saved, !ssid.isEmpty else {
            throw CameraError("Não encontrei a câmera por Bluetooth. Ligue o Pod, conecte o Mac na rede “GO 3S ….OSC” pelo menu Wi-Fi e clique em Conectar de novo.")
        }
        setStatus("Entrando na rede Wi-Fi \(ssid)…")
        var joined = false
        var lastMessage = ""
        Thread.sleep(forTimeInterval: 2)
        for attempt in 1...6 {
            let (ok, message) = WiFi.join(ssid: ssid, password: credentials?.password)
            lastMessage = message
            if ok {
                joined = true
                break
            }
            log("Wi-Fi: tentativa \(attempt) falhou: \(message)")
            Thread.sleep(forTimeInterval: 5)
        }
        if !joined {
            throw CameraError("O Mac não conseguiu entrar na rede \(ssid) (\(lastMessage)). Conecte pelo menu Wi-Fi e clique em Conectar de novo.")
        }
        UserDefaults.standard.set(ssid, forKey: "cameraSSID")
        setStatus("Esperando a câmera responder…")
        for _ in 0..<15 {
            if TCPProbe.reachable(host: CameraSession.host, port: CameraSession.port, timeout: 2) {
                return
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw CameraError("Entrei na rede \(ssid), mas a câmera não respondeu. Reinicie câmera e Pod (botão por 7 s) e tente de novo.")
    }

    // MARK: desconectar

    /// Pede para a câmera desligar o Wi-Fi e religa o Wi-Fi do Mac, para ele
    /// voltar sozinho à rede normal.
    func disconnect() {
        if busy { return }
        busy = true
        worker.async { self.disconnectFlow() }
    }

    private func disconnectFlow() {
        defer { ui { self.busy = false } }
        setStatus("Desconectando da câmera…")
        if let session = session, session.alive {
            let response = session.command(Proto.cmdCloseCameraWifi, [], timeout: 5)
            let code = response?.code ?? 0
            log("Desligar Wi-Fi da câmera: código \(code)")
        }
        closeSession()
        let interface = WiFi.interfaceName()
        _ = Shell.run("/usr/sbin/networksetup", ["-setairportpower", interface, "off"])
        Thread.sleep(forTimeInterval: 1.5)
        _ = Shell.run("/usr/sbin/networksetup", ["-setairportpower", interface, "on"])
        ui {
            self.connected = false
            self.stage = .idle
            self.files = []
            self.selected = []
            self.status = "Desconectado. O Mac deve voltar ao Wi-Fi normal em alguns segundos."
        }
        log("Desconectado; Wi-Fi do Mac reiniciado")
    }

    // MARK: importar

    func cancel() {
        flagLock.lock()
        cancelRequested = true
        flagLock.unlock()
        setStatus("Cancelando depois do arquivo atual…")
    }

    private var isCancelled: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return cancelRequested
    }

    func startImport() {
        if busy || !connected { return }
        let list = visibleFiles.filter { selected.contains($0.id) }
        if list.isEmpty { return }
        let destination = destinationPath
        busy = true
        importing = true
        fileFraction = 0
        flagLock.lock()
        cancelRequested = false
        flagLock.unlock()
        worker.async { self.importFlow(list, destination: destination) }
    }

    private func setFile(_ id: String, _ status: RemoteFile.Status, _ detail: String) {
        ui {
            if let index = self.files.firstIndex(where: { $0.id == id }) {
                self.files[index].status = status
                self.files[index].detail = detail
                if status == .done || status == .onMac {
                    self.selected.remove(id)
                }
            }
        }
    }

    private func importFlow(_ list: [RemoteFile], destination: String) {
        defer {
            ui {
                self.busy = false
                self.importing = false
            }
        }
        guard let session = session, session.alive else {
            ui {
                self.connected = false
                self.status = "A sessão com a câmera caiu. Clique em Conectar de novo."
            }
            return
        }
        let directory = URL(fileURLWithPath: destination, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            ui { self.status = "Não consegui criar a pasta de destino: \(error.localizedDescription)" }
            return
        }

        var downloaded = 0
        var skipped = 0
        var failed = 0
        var totalBytes: Int64 = 0
        let started = Date()
        log("Importando \(list.count) arquivos para \(destination)")

        for (index, file) in list.enumerated() {
            if isCancelled { break }
            if !session.alive {
                let reason = session.failure ?? "motivo desconhecido"
                log("Sessão caiu: \(reason)")
                break
            }
            let overall = Double(index) / Double(max(list.count, 1))
            setFile(file.id, .downloading, "baixando…")
            ui {
                self.fileFraction = 0
                self.overallFraction = overall
                self.overallText = "Arquivo \(index + 1) de \(list.count)"
                self.progressText = file.name
            }
            let fileStart = Date()
            var lastTick = Date.distantPast
            do {
                let outcome = try Downloader.fetch(
                    uri: file.uri,
                    name: file.name,
                    directory: directory,
                    modified: file.date,
                    isCancelled: { [weak self] in self?.isCancelled ?? true },
                    progress: { [weak self] received, total in
                        let now = Date()
                        if now.timeIntervalSince(lastTick) < 0.3 { return }
                        lastTick = now
                        let elapsed = max(now.timeIntervalSince(fileStart), 0.001)
                        let fraction = total.map { $0 > 0 ? Double(received) / Double($0) : 0 } ?? 0
                        let speed = Double(received) / elapsed / 1e6
                        let totalText = total.map { Format.bytes($0) } ?? "?"
                        let speedText = String(format: "%.1f", speed)
                        let text = "\(file.name)  ·  \(Format.bytes(received)) de \(totalText)  ·  \(speedText) MB/s"
                        DispatchQueue.main.async {
                            self?.fileFraction = fraction
                            self?.progressText = text
                        }
                    }
                )
                switch outcome {
                case .alreadyThere(let size):
                    skipped += 1
                    setFile(file.id, .onMac, "já no Mac (\(Format.bytes(size)))")
                case .downloaded(let bytes):
                    downloaded += 1
                    totalBytes += bytes
                    setFile(file.id, .done, "importado")
                    log("OK \(file.name) \(Format.bytes(bytes))")
                }
            } catch {
                let message = (error as? CameraError)?.message ?? error.localizedDescription
                if isCancelled {
                    setFile(file.id, .remote, "")
                    break
                }
                failed += 1
                setFile(file.id, .failed, message)
                log("FALHA \(file.name): \(message)")
            }
        }

        let seconds = Int(Date().timeIntervalSince(started))
        var summary = "\(downloaded) importados (\(Format.bytes(totalBytes)) em \(seconds) s)"
        if skipped > 0 { summary += ", \(skipped) já estavam no Mac" }
        if failed > 0 { summary += ", \(failed) com falha" }
        if isCancelled { summary = "Cancelado. " + summary }
        log(summary)
        let stillAlive = session.alive
        ui {
            self.status = summary + "."
            self.progressText = ""
            self.overallText = ""
            self.overallFraction = 0
            self.fileFraction = 0
            if !stillAlive {
                self.connected = false
                self.stage = .idle
                self.status = summary + ". A sessão com a câmera caiu; clique em Conectar para continuar."
            }
        }
    }
}
