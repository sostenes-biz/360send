import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 0) {
            updateBar
            header
            if model.busy && !model.importing && model.stage != .idle && model.stage != .ready {
                StageStrip(stage: model.stage, usedBluetooth: model.usedBluetooth)
            }
            Divider()
            if model.files.isEmpty {
                emptyState
            } else {
                selectionBar
                Divider()
                fileList
            }
            Divider()
            footer
            if showLog {
                Divider()
                logPanel
            }
        }
        .frame(minWidth: 880, minHeight: 660)
        .onAppear {
            model.checkForUpdates(userInitiated: false)
        }
    }

    // MARK: atualização

    @ViewBuilder
    private var updateBar: some View {
        if let info = model.update {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundColor(.white)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Versão \(info.version) disponível")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(model.updateMessage.isEmpty ? firstLine(info.notes) : model.updateMessage)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                }
                Spacer()
                if model.updating {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Atualizar agora") {
                        model.installUpdate()
                    }
                    .disabled(model.importing)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.accentColor)
        } else if !model.updateMessage.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundColor(.secondary)
                Text(model.updateMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Fechar") {
                    model.dismissUpdateMessage()
                }
                .buttonStyle(.link)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    private func firstLine(_ text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        return line.isEmpty ? "Clique para baixar e reiniciar o app." : line
    }

    // MARK: cabeçalho

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 48, height: 48)
                Image(systemName: "camera.aperture")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundColor(.accentColor)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("360send")
                        .font(.title2)
                        .bold()
                    StatusPill(connected: model.connected, busy: model.busy && !model.importing)
                }
                Text(model.status)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if model.busy && !model.importing {
                ProgressView()
                    .controlSize(.small)
            }
            if model.connected {
                Button("Desconectar") {
                    model.disconnect()
                }
                .disabled(model.busy)
            }
            Button(model.connected ? "Atualizar lista" : "Conectar") {
                model.connect()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy)
        }
        .padding(16)
    }

    // MARK: vazio

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: model.connected ? "checkmark.circle" : "antenna.radiowaves.left.and.right")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text(model.connected ? "Nenhum arquivo na câmera" : "Conecte a câmera para ver os arquivos")
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Label("Ligue o Action Pod com a câmera dentro, sem cabo USB.", systemImage: "1.circle")
                Label("Clique em Conectar: o app acha a câmera por Bluetooth e entra no Wi-Fi dela.", systemImage: "2.circle")
                Label("Na primeira vez, confirme na tela do Pod.", systemImage: "3.circle")
            }
            .font(.callout)
            .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: seleção e lista

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Label("\(model.videoCount) vídeos", systemImage: "video")
            Label("\(model.photoCount) fotos", systemImage: "photo")
            Label("\(model.newCount) novos", systemImage: "sparkles")
            Spacer()
            Toggle("Mostrar prévias .lrv", isOn: $model.includePreviews)
                .toggleStyle(.checkbox)
            Button("Selecionar novos") {
                model.selectNew()
            }
            .disabled(model.busy)
            Button("Limpar seleção") {
                model.selectNone()
            }
            .disabled(model.busy)
        }
        .font(.callout)
        .foregroundColor(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var fileList: some View {
        List {
            ForEach(model.days, id: \.self) { day in
                Section(header: dayHeader(day)) {
                    ForEach(model.filesOn(day)) { file in
                        FileRow(file: file, isOn: binding(for: file), locked: model.busy)
                    }
                }
            }
        }
        .listStyle(.inset)
        .frame(minHeight: 260)
    }

    private func dayHeader(_ day: String) -> some View {
        HStack {
            Text(DayFormat.title(day))
                .font(.headline)
            Text("\(model.filesOn(day).count)")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
            Spacer()
            Button("Selecionar dia") {
                model.select(day: day, on: true)
            }
            .buttonStyle(.link)
            .disabled(model.busy)
            Button("Desmarcar") {
                model.select(day: day, on: false)
            }
            .buttonStyle(.link)
            .disabled(model.busy)
        }
        .padding(.vertical, 2)
    }

    private func binding(for file: RemoteFile) -> Binding<Bool> {
        return Binding<Bool>(
            get: { model.isSelected(file) },
            set: { model.setSelected(file, $0) }
        )
    }

    // MARK: rodapé

    private var importTitle: String {
        let count = model.selectedCount
        return count == 0 ? "Importar" : "Importar \(count)"
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.importing {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(model.overallText)
                            .font(.callout)
                            .bold()
                        Spacer()
                        Text(model.progressText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    ProgressView(value: model.fileFraction)
                    ProgressView(value: model.overallFraction)
                        .tint(.secondary)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundColor(.secondary)
                Text(model.destinationPath)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Escolher…") {
                    model.chooseDestination()
                }
                .disabled(model.busy)
                Button("Abrir") {
                    model.openDestination()
                }
                Spacer()
                Button(showLog ? "Ocultar registro" : "Registro") {
                    showLog.toggle()
                }
                .buttonStyle(.link)
                if model.importing {
                    Button("Cancelar") {
                        model.cancel()
                    }
                }
                Button(importTitle) {
                    model.startImport()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy || !model.connected || model.selectedCount == 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(model.logText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(height: 170)
            .background(Color(nsColor: .textBackgroundColor))
            HStack {
                Button("Copiar registro") {
                    model.copyLog()
                }
                Text("Versão \(model.appVersion)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Verificar atualizações") {
                    model.checkForUpdates(userInitiated: true)
                }
                .disabled(model.updating)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

// MARK: componentes

struct StatusPill: View {
    let connected: Bool
    let busy: Bool

    private var color: Color {
        if busy { return .orange }
        return connected ? .green : .secondary
    }

    private var label: String {
        if busy { return "Trabalhando" }
        return connected ? "Conectado" : "Desconectado"
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption)
                .foregroundColor(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.14)))
    }
}

struct StageStrip: View {
    let stage: ConnectionStage
    let usedBluetooth: Bool

    private var steps: [(ConnectionStage, String, String)] {
        var list: [(ConnectionStage, String, String)] = []
        if usedBluetooth {
            list.append((.bluetooth, "Bluetooth", "dot.radiowaves.left.and.right"))
            list.append((.wifi, "Wi-Fi", "wifi"))
        }
        list.append((.session, "Sessão", "link"))
        list.append((.listing, "Arquivos", "list.bullet"))
        return list
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<steps.count, id: \.self) { index in
                let step = steps[index]
                StageChip(title: step.1, icon: step.2, state: state(for: step.0))
                if index < steps.count - 1 {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func state(for step: ConnectionStage) -> Int {
        if stage.rawValue > step.rawValue { return 2 }
        if stage.rawValue == step.rawValue { return 1 }
        return 0
    }
}

struct StageChip: View {
    let title: String
    let icon: String
    /// 0 = pendente, 1 = em andamento, 2 = concluído
    let state: Int

    private var color: Color {
        switch state {
        case 2: return .green
        case 1: return .accentColor
        default: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: state == 2 ? "checkmark.circle.fill" : icon)
            Text(title)
        }
        .font(.caption)
        .foregroundColor(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(state == 0 ? 0.08 : 0.15)))
    }
}

struct FileRow: View {
    let file: RemoteFile
    let isOn: Binding<Bool>
    let locked: Bool

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(locked)
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(tint.opacity(0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: iconName)
                    .foregroundColor(tint)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.time)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if file.status == .downloading {
                ProgressView()
                    .controlSize(.small)
            }
            StatusBadge(status: file.status, detail: file.detail)
        }
        .padding(.vertical, 2)
    }

    private var iconName: String {
        switch file.kind {
        case .video: return "video.fill"
        case .photo: return "photo.fill"
        case .preview: return "film"
        }
    }

    private var tint: Color {
        switch file.kind {
        case .video: return .blue
        case .photo: return .purple
        case .preview: return .gray
        }
    }
}

struct StatusBadge: View {
    let status: RemoteFile.Status
    let detail: String

    private var label: String {
        switch status {
        case .remote: return "Novo"
        case .onMac: return detail.isEmpty ? "No Mac" : detail
        case .downloading: return "Baixando"
        case .done: return "Importado"
        case .failed: return detail.isEmpty ? "Falhou" : detail
        }
    }

    private var color: Color {
        switch status {
        case .remote: return .accentColor
        case .onMac: return .secondary
        case .downloading: return .orange
        case .done: return .green
        case .failed: return .red
        }
    }

    var body: some View {
        Text(label)
            .font(.caption)
            .foregroundColor(color)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.13)))
            .frame(maxWidth: 320, alignment: .trailing)
    }
}

enum DayFormat {
    /// "2026-11-28" -> "sábado, 28 de novembro de 2026"
    static func title(_ day: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: day) else { return day }
        let output = DateFormatter()
        output.locale = Locale(identifier: "pt_BR")
        output.dateFormat = "EEEE, d 'de' MMMM 'de' yyyy"
        return output.string(from: date)
    }
}
