import Foundation
import CoreWLAN

enum Shell {
    /// Executa um binário do sistema e devolve (código de saída, saída combinada).
    static func run(_ path: String, _ arguments: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

enum WiFi {
    static func interfaceName() -> String {
        return CWWiFiClient.shared().interface()?.interfaceName ?? "en0"
    }

    /// Pede ao macOS para entrar na rede. Sem senha, o sistema usa a que
    /// estiver salva nas Chaves. Devolve (sucesso, mensagem do sistema).
    static func join(ssid: String, password: String?) -> (Bool, String) {
        var arguments = ["-setairportnetwork", interfaceName(), ssid]
        if let password = password, !password.isEmpty {
            arguments.append(password)
        }
        let (code, output) = Shell.run("/usr/sbin/networksetup", arguments)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // O networksetup devolve código 0 mesmo quando falha; o erro vem no texto.
        return (code == 0 && text.isEmpty, text)
    }
}
