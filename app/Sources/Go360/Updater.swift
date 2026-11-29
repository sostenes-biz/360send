import Foundation
import CryptoKit

struct UpdateInfo {
    let version: String
    let notes: String
    let zipURL: URL
    let sha256: String?
}

/// Atualização pelo GitHub Releases do repositório indicado em
/// `Go360UpdateRepo` (Info.plist). A release precisa ter o arquivo `360send.zip`
/// (o nome antigo `360go.zip` ainda é aceito).
/// Os métodos são bloqueantes: chame-os fora da thread principal.
enum Updater {
    static let assetNames = ["360send.zip", "360go.zip"]

    static var repo: String {
        return (Bundle.main.object(forInfoDictionaryKey: "Go360UpdateRepo") as? String) ?? ""
    }

    static var currentVersion: String {
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func fetch(_ request: URLRequest) throws -> (Data, Int) {
        let sem = DispatchSemaphore(value: 0)
        let result = Box<(Data?, Int, Error?)>((nil, 0, nil))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            result.value = (data, status, error)
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let error = result.value.2 {
            throw CameraError("Sem acesso à internet para checar atualizações (\(error.localizedDescription)).")
        }
        return (result.value.0 ?? Data(), result.value.1)
    }

    /// Devolve a versão mais nova publicada, ou nil se não houver.
    static func fetchLatest() throws -> UpdateInfo? {
        let name = repo
        guard !name.isEmpty, let url = URL(string: "https://api.github.com/repos/\(name)/releases/latest") else {
            throw CameraError("Repositório de atualizações não configurado.")
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, status) = try fetch(request)
        if status == 404 { return nil }
        guard status == 200 else {
            throw CameraError("O GitHub respondeu \(status) ao checar atualizações.")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CameraError("Resposta inesperada do GitHub.")
        }
        let tag = (json["tag_name"] as? String) ?? ""
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let notes = (json["body"] as? String) ?? ""
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        var chosen: [String: Any]?
        for name in assetNames {
            if let match = assets.first(where: { ($0["name"] as? String) == name }) {
                chosen = match
                break
            }
        }
        guard let asset = chosen,
              let link = asset["browser_download_url"] as? String,
              let zipURL = URL(string: link) else {
            return nil
        }
        var digest: String?
        if let value = asset["digest"] as? String, value.hasPrefix("sha256:") {
            digest = String(value.dropFirst(7)).lowercased()
        }
        guard isNewer(version, than: currentVersion) else { return nil }
        return UpdateInfo(version: version, notes: notes, zipURL: zipURL, sha256: digest)
    }

    /// Baixa, confere e agenda a troca do app. Depois de voltar sem erro, o
    /// chamador deve encerrar o app; um script troca o bundle e reabre.
    static func install(_ info: UpdateInfo, status: (String) -> Void) throws {
        let fm = FileManager.default
        let bundleURL = Bundle.main.bundleURL
        let bundlePath = bundleURL.path
        guard bundlePath.hasSuffix(".app") else {
            throw CameraError("Este executável não está dentro de um app; atualize pelo build.")
        }
        if bundlePath.contains("/AppTranslocation/") || bundlePath.hasPrefix("/Volumes/") {
            throw CameraError("Mova o 360send para a pasta Aplicativos e abra de lá antes de atualizar.")
        }
        guard fm.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path) else {
            throw CameraError("Sem permissão para gravar na pasta onde o 360send está instalado.")
        }

        let work = fm.temporaryDirectory.appendingPathComponent("360send-update-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        status("Baixando a versão \(info.version)…")
        var request = URLRequest(url: info.zipURL)
        request.timeoutInterval = 60
        let (data, code) = try fetch(request)
        guard code == 200, !data.isEmpty else {
            throw CameraError("Não consegui baixar a atualização (HTTP \(code)).")
        }
        if let expected = info.sha256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                throw CameraError("O arquivo baixado não confere com o publicado. Atualização cancelada.")
            }
        }
        let zip = work.appendingPathComponent("update.zip")
        try data.write(to: zip)

        status("Conferindo a atualização…")
        let unpacked = work.appendingPathComponent("novo")
        let (unzipCode, unzipOutput) = Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard unzipCode == 0 else {
            throw CameraError("Não consegui abrir o pacote da atualização (\(unzipOutput)).")
        }
        let unpackedItems = (try? fm.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)) ?? []
        guard let newApp = unpackedItems.first(where: { $0.pathExtension == "app" }) else {
            throw CameraError("O pacote baixado não contém o app.")
        }
        guard let newBundle = Bundle(url: newApp),
              newBundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              let newVersion = newBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              isNewer(newVersion, than: currentVersion) else {
            throw CameraError("O pacote baixado não é uma versão mais nova do 360send.")
        }
        let (signCode, _) = Shell.run("/usr/bin/codesign", ["--verify", "--deep", newApp.path])
        guard signCode == 0 else {
            throw CameraError("A assinatura do pacote baixado está inválida. Atualização cancelada.")
        }

        let script = work.appendingPathComponent("trocar.sh")
        let lines = [
            "#!/bin/bash",
            "PID=\"$1\"",
            "OLD=\"$2\"",
            "NEW=\"$3\"",
            "for i in $(seq 1 150); do",
            "  kill -0 \"$PID\" 2>/dev/null || break",
            "  sleep 0.2",
            "done",
            "BACKUP=\"$OLD.anterior\"",
            "rm -rf \"$BACKUP\"",
            "if mv \"$OLD\" \"$BACKUP\" && /usr/bin/ditto \"$NEW\" \"$OLD\"; then",
            "  rm -rf \"$BACKUP\"",
            "else",
            "  rm -rf \"$OLD\"",
            "  mv \"$BACKUP\" \"$OLD\"",
            "fi",
            "/usr/bin/xattr -dr com.apple.quarantine \"$OLD\" 2>/dev/null",
            "/usr/bin/open \"$OLD\""
        ]
        try lines.joined(separator: "\n").write(to: script, atomically: true, encoding: .utf8)

        status("Reiniciando para concluir…")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), bundlePath, newApp.path]
        do {
            try process.run()
        } catch {
            throw CameraError("Não consegui iniciar a troca do app (\(error.localizedDescription)).")
        }
    }
}
