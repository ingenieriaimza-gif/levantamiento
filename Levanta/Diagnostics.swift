import ARKit
import AVFoundation
import MetricKit
import SwiftUI
import UIKit
import os

/// «Caja negra» de la app: anota lo que va pasando (errores, avisos, cierres) en un archivo de texto que se puede
/// mandar por WhatsApp o que la app deja sola en la PC al conectarse. Solo datos técnicos: ni fotos ni ubicación.
final class Diag: NSObject, MXMetricManagerSubscriber {
    static let shared = Diag()

    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("reporte_levanta.txt")
    private let queue = DispatchQueue(label: "levanta.diag")
    private var last = ""

    static func log(_ text: String) { shared.write(text) }

    private func write(_ text: String) {
        queue.async {
            // lo mismo repetido seguido no se vuelve a anotar
            guard text != self.last else { return }
            self.last = text
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "MM-dd HH:mm:ss"
            let line = Data("\(f.string(from: Date()))  \(text)\n".utf8)
            if let h = try? FileHandle(forWritingTo: self.url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: line)
            } else {
                try? line.write(to: self.url)
            }
        }
    }

    /// Texto del reporte (lo más reciente al final), con un tope para que se pueda mandar fácil.
    func text(limit: Int = 200_000) -> String {
        queue.sync {
            guard let data = try? Data(contentsOf: url) else { return "" }
            return String(decoding: data.suffix(limit), as: UTF8.self)
        }
    }

    func start() {
        // que el archivo no crezca sin fin
        if let data = try? Data(contentsOf: url), data.count > 400_000 {
            try? Data(data.suffix(200_000)).write(to: url)
        }
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        write("=== Abre la app \(PCLink.ownVersion) (\(PCLink.ownBuild)) · \(model) · iOS "
              + "\(ProcessInfo.processInfo.operatingSystemVersionString)")
        if UserDefaults.standard.bool(forKey: "diagForeground") {
            write("!!! La vez anterior la app se cerró estando en pantalla (se cayó o la cerraste desde el selector)")
        }
        NSSetUncaughtExceptionHandler { e in
            let line = "!!! Excepción: \(e.name.rawValue) · \(e.reason ?? "") · "
                + e.callStackSymbols.prefix(12).joined(separator: " | ")
            Diag.shared.write(line)
            Diag.shared.queue.sync {}
        }
        MXMetricManager.shared.add(self)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            Diag.log("!! iOS avisa poca memoria (quedan \(os_proc_available_memory() / 1_048_576) MB)")
        }
        nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in
            let names = ["normal", "tibio", "caliente", "muy caliente"]
            let n = ProcessInfo.processInfo.thermalState.rawValue
            Diag.log("Temperatura: \(names.indices.contains(n) ? names[n] : "\(n)")")
        }
    }

    func foreground(_ active: Bool) {
        UserDefaults.standard.set(active, forKey: "diagForeground")
        write(active ? "App en pantalla" : "App fuera de pantalla")
    }

    // iOS entrega aquí el detalle técnico de los cierres (normalmente la siguiente vez que se abre la app)
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            let json = String(decoding: p.jsonRepresentation().prefix(12_000), as: UTF8.self)
            write("!!! Informe de iOS sobre un fallo:\n\(json)")
        }
    }
}

// MARK: - «Probar todo»

/// Revisa en el iPhone real lo que la app necesita. Cada línea queda en el reporte.
@MainActor
enum SelfTest {
    static func run(engine: ScanEngine, step: @escaping (String) -> Void) async {
        func add(_ ok: Bool, _ text: String) {
            let line = (ok ? "✅ " : "❌ ") + text
            Diag.log("PRUEBA \(line)")
            step(line)
        }
        add(AVCaptureDevice.authorizationStatus(for: .video) == .authorized, "Permiso de cámara")
        add(ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh), "LiDAR para escanear espacios")
        add(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth), "Profundidad del LiDAR en ARKit")
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        add(free > 2_000_000_000, String(format: "Espacio libre: %.1f GB", Double(free) / 1e9))
        let mb = os_proc_available_memory() / 1_048_576
        add(mb > 800, "Memoria disponible: \(mb) MB")
        add(engine.link.isConnected, "PC: \(engine.link.state.text)")
        if engine.link.isConnected { add(engine.link.pcSupportsHand, "El programa de la PC está al día") }

        // las dos cámaras de «Pieza en la mano», encendidas de verdad unos segundos
        guard !engine.isScanning else {
            add(false, "Cámaras de «Pieza en la mano»: detén el escaneo y vuelve a probar")
            return
        }
        engine.pauseCameraForHand()
        for camera in HandCamera.allCases {
            step("… probando la cámara \(camera.title)")
            let test = HandCapture()
            let result = await test.selfTest(camera)
            add(result.ok, "Cámara \(camera.title): \(result.text)")
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        engine.resumeCameraAfterModel()
    }
}

/// Sección de Ajustes para probar y mandar el reporte.
struct DiagnosticsSection: View {
    @ObservedObject var engine: ScanEngine
    @ObservedObject var link: PCLink
    @State private var lines: [String] = []
    @State private var running = false
    @State private var comment = ""
    @State private var sentToPC = false

    var body: some View {
        Section {
            Button {
                running = true
                lines = []
                Task {
                    await SelfTest.run(engine: engine) { line in
                        if lines.last?.hasPrefix("…") == true { lines.removeLast() }
                        lines.append(line)
                    }
                    running = false
                }
            } label: {
                Label(running ? "Probando…" : "Probar todo", systemImage: "checklist")
            }
            .disabled(running || engine.isScanning)
            ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element).font(.footnote) }
            TextField("¿Qué falló? (qué tocaste y qué pasó)", text: $comment, axis: .vertical)
                .lineLimit(2...6)
                .submitLabel(.done)
            ShareLink(item: Diag.shared.url) {
                Label("Enviar el reporte (WhatsApp, correo…)", systemImage: "square.and.arrow.up")
            }
            .simultaneousGesture(TapGesture().onEnded { note() })
            if link.isConnected {
                Button {
                    note()
                    link.sendReport()
                    sentToPC = true
                } label: {
                    Label(sentToPC ? "Guardado en la PC" : "Guardar el reporte en la PC", systemImage: "desktopcomputer")
                }
            }
        } header: {
            Text("Reportar un fallo")
        } footer: {
            Text("El reporte solo lleva datos técnicos y lo que escribas; no lleva fotos ni ubicación.")
        }
    }

    private func note() {
        let t = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { Diag.log("COMENTARIO: \(t)") }
    }
}
