import UIKit
import Foundation
import os

/// Vigila lo que hace que iOS cierre o trabe una app de escaneo: la memoria que queda antes de que el sistema la
/// cierre y el calor del iPhone. Avisa con tiempo para que el escaneo siga (la vista previa se aligera) en lugar de
/// que la app se cierre sola.
///
/// Se actualiza cada 2 s en el hilo principal. `level` se puede leer desde cualquier hilo.
final class SystemHealth: ObservableObject {

    enum Level: Int, Comparable {
        case normal = 0       // todo bien
        case caution = 1      // calor o memoria al límite: se aligera la vista previa
        case critical = 2     // a punto de que iOS cierre la app: la vista previa deja de crecer

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// Aviso que se muestra sobre la cámara (nil = nada que avisar).
    struct Notice: Equatable {
        let text: String
        let symbol: String
        let critical: Bool
    }

    @Published private(set) var notice: Notice?

    /// Se llama (en el hilo principal) cuando cambia el nivel.
    var onLevelChange: ((Level) -> Void)?

    // lectura desde cualquier hilo
    private let lock = NSLock()
    private var storedLevel: Level = .normal
    var level: Level {
        lock.lock()
        defer { lock.unlock() }
        return storedLevel
    }

    /// Memoria disponible (en bytes) por debajo de la cual se aligera / se detiene la vista previa.
    private let cautionBytes = 800 * 1_048_576
    private let criticalBytes = 380 * 1_048_576
    /// Cuánto tiempo seguido tiene que verse mejor para bajar de nivel (evita que el aviso parpadee).
    private let calmSeconds: TimeInterval = 6

    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var warningUntil = Date.distantPast
    private var calmSince: Date?

    /// Solo para las capturas de pantalla de prueba (ver DemoMode).
    func demoNotice(_ text: String, symbol: String, critical: Bool) {
        notice = Notice(text: text, symbol: symbol, critical: critical)
    }

    /// Empieza a vigilar (una sola vez).
    func start() {
        guard timer == nil else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            // iOS ya avisó que falta memoria: por un rato se trata como crítico
            self?.warningUntil = Date().addingTimeInterval(20)
            self?.evaluate()
        })
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.evaluate()
        })
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.evaluate() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        evaluate()
    }

    deinit {
        timer?.invalidate()
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    /// Bytes que le quedan a la app antes de que iOS la cierre por memoria (0 si no se puede saber).
    static func availableMemoryBytes() -> Int {
        let v = os_proc_available_memory()
        return v > 0 ? Int(v) : 0
    }

    private func evaluate() {
        var target = Level.normal
        var text: String?
        var symbol = "exclamationmark.triangle.fill"

        switch ProcessInfo.processInfo.thermalState {
        case .serious:
            target = .caution
            text = "El iPhone está caliente: se aligeró la vista en vivo para que no se trabe."
            symbol = "thermometer.sun.fill"
        case .critical:
            target = .critical
            text = "El iPhone está muy caliente: la vista previa se detuvo. Deja que se enfríe; lo escaneado se conserva."
            symbol = "thermometer.sun.fill"
        default:
            break
        }

        let free = Self.availableMemoryBytes()
        let warned = Date() < warningUntil
        if warned || (free > 0 && free < criticalBytes) {
            if target < .critical {
                target = .critical
                text = "Memoria casi llena: la vista previa dejó de crecer. El escaneo sigue guardándose."
                symbol = "memorychip"
            }
        } else if free > 0 && free < cautionBytes && target < .caution {
            target = .caution       // sin aviso: solo se aligera la vista previa
        }

        // sube al instante; baja solo después de unos segundos tranquilo
        let current = level
        var next = target
        if target < current {
            let since = calmSince ?? Date()
            calmSince = since
            if Date().timeIntervalSince(since) < calmSeconds { next = current }
        } else {
            calmSince = nil
        }

        let newNotice: Notice?
        if next == target, let text {
            newNotice = Notice(text: text, symbol: symbol, critical: next == .critical)
        } else if next == current {
            newNotice = notice          // mientras se espera para bajar, el aviso se queda
        } else {
            newNotice = nil
        }
        let shown = next == .normal ? nil : newNotice
        if shown != notice { notice = shown }

        if next != current {
            lock.lock()
            storedLevel = next
            lock.unlock()
            calmSince = nil
            onLevelChange?(next)
        }
    }
}
