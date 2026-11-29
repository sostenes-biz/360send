import Foundation

enum DownloadOutcome {
    case alreadyThere(Int64)
    case downloaded(Int64)
}

/// Download HTTP com retomada. Bloqueante: use fora da thread principal.
enum Downloader {
    private static let quickSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    static func url(for uri: String) -> URL? {
        let path = uri.hasPrefix("/") ? uri : "/" + uri
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "http://\(CameraSession.host)\(encoded)")
    }

    /// Tamanho informado pela câmera (via Content-Range), ou nil.
    static func remoteSize(_ url: URL) -> Int64? {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 15
        let sem = DispatchSemaphore(value: 0)
        let result = Box<Int64?>(nil)
        let task = quickSession.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                if let range = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = range.lastIndex(of: "/") {
                    let tail = String(range[range.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
                    result.value = Int64(tail)
                } else if http.statusCode == 200, http.expectedContentLength >= 0 {
                    result.value = http.expectedContentLength
                }
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        return result.value
    }

    /// Baixa `uri` para `directory`, retomando um `.part` se existir.
    /// `progress(recebidoTotal, tamanhoTotal)` é chamado durante a transferência.
    static func fetch(uri: String,
                      name: String,
                      directory: URL,
                      modified: Date?,
                      isCancelled: @escaping () -> Bool,
                      progress: @escaping (Int64, Int64?) -> Void) throws -> DownloadOutcome {
        guard let url = url(for: uri) else {
            throw CameraError("Endereço inválido para \(name).")
        }
        let fm = FileManager.default
        let finalURL = directory.appendingPathComponent(name)
        let partURL = directory.appendingPathComponent(name + ".part")
        let size = remoteSize(url)

        if let size = size, let existing = fileSize(finalURL), existing == size {
            return .alreadyThere(size)
        }

        var start: Int64 = fileSize(partURL) ?? 0
        if let size = size, start > size { start = 0 }
        if let size = size, start == size, size > 0 {
            try finish(partURL: partURL, finalURL: finalURL, modified: modified)
            return .downloaded(0)
        }

        let transfer = Transfer(partURL: partURL, startOffset: start, total: size, isCancelled: isCancelled, progress: progress)
        try transfer.run(url: url)

        let written = fileSize(partURL) ?? 0
        if let size = size, written != size {
            throw CameraError("\(name) veio incompleto (\(Format.bytes(written)) de \(Format.bytes(size))). Importe de novo para retomar.")
        }
        if fm.fileExists(atPath: finalURL.path) {
            try fm.removeItem(at: finalURL)
        }
        try finish(partURL: partURL, finalURL: finalURL, modified: modified)
        return .downloaded(transfer.received)
    }

    private static func finish(partURL: URL, finalURL: URL, modified: Date?) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: finalURL.path) {
            try fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: partURL, to: finalURL)
        if let modified = modified {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: finalURL.path)
        }
    }

    static func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }
}

/// Uma transferência: grava em disco conforme os dados chegam.
private final class Transfer: NSObject, URLSessionDataDelegate {
    private let partURL: URL
    private var startOffset: Int64
    private let total: Int64?
    private let isCancelled: () -> Bool
    private let progress: (Int64, Int64?) -> Void
    private let sem = DispatchSemaphore(value: 0)
    private var handle: FileHandle?
    private var status = 0
    private var failure: Error?
    private var writeError: String?
    private var cancelledByUser = false
    private(set) var received: Int64 = 0

    init(partURL: URL, startOffset: Int64, total: Int64?, isCancelled: @escaping () -> Bool, progress: @escaping (Int64, Int64?) -> Void) {
        self.partURL = partURL
        self.startOffset = startOffset
        self.total = total
        self.isCancelled = isCancelled
        self.progress = progress
        super.init()
    }

    func run(url: URL) throws {
        var request = URLRequest(url: url)
        if startOffset > 0 {
            request.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 48 * 3600
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        sem.wait()
        session.finishTasksAndInvalidate()

        if cancelledByUser {
            throw CameraError("Importação cancelada.")
        }
        if let writeError = writeError {
            throw CameraError("Erro ao gravar no disco: \(writeError)")
        }
        if status != 200 && status != 206 {
            if let failure = failure, status == 0 {
                throw CameraError("Falha de rede: \(failure.localizedDescription)")
            }
            throw CameraError("A câmera respondeu HTTP \(status).")
        }
        if let failure = failure {
            throw CameraError("Transferência interrompida: \(failure.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            completionHandler(.cancel)
            return
        }
        if status == 200 { startOffset = 0 }
        let fm = FileManager.default
        if startOffset == 0 || !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
            startOffset = 0
        }
        do {
            let fileHandle = try FileHandle(forWritingTo: partURL)
            if startOffset > 0 {
                try fileHandle.seekToEnd()
            }
            handle = fileHandle
            completionHandler(.allow)
        } catch {
            writeError = error.localizedDescription
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle = handle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            writeError = error.localizedDescription
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        progress(startOffset + received, total)
        if isCancelled() {
            cancelledByUser = true
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        failure = error
        try? handle?.close()
        handle = nil
        sem.signal()
    }
}

enum Format {
    static func bytes(_ value: Int64) -> String {
        let v = Double(value)
        if v >= 1e9 { return String(format: "%.1f GB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.1f MB", v / 1e6) }
        if v >= 1e3 { return String(format: "%.0f KB", v / 1e3) }
        return "\(value) B"
    }
}
