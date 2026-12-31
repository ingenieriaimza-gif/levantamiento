import Foundation
import Network
import Combine

/// Enlace con el programa de la PC por red local (Wi-Fi, hotspot del iPhone o de Windows, USB).
/// Encuentra la PC sola por Bonjour (_levanta._tcp) o usa la dirección escrita a mano,
/// envía los cuadros por WebSocket y recibe la malla fusionada en vivo.
final class PCLink: NSObject, ObservableObject, URLSessionWebSocketDelegate {

    enum State: Equatable {
        case off, searching, connecting(String), connected(String), failed(String)

        var text: String {
            switch self {
            case .off: return "Apagado"
            case .searching: return "Buscando la PC en la red…"
            case .connecting(let a): return "Conectando a \(a)…"
            case .connected(let a): return "Conectado a \(a)"
            case .failed(let m): return m
            }
        }
    }

    @Published private(set) var state: State = .off {
        willSet { if newValue != state { Diag.log("PC: \(newValue.text)") } }
    }
    @Published private(set) var pcFrames = 0
    @Published private(set) var pcMessage = ""
    @Published private(set) var pcProcessing = false
    /// Avance de "crear el modelo 3D" en la PC (0–1), etapa y segundos restantes.
    @Published private(set) var pcProgress: Double?
    /// Espacio libre en la PC y cuántas horas de escaneo caben ahí.
    @Published private(set) var pcFreeGB: Double?
    @Published private(set) var pcFreeHours: Double?
    @Published private(set) var pcDiskFull = false
    /// El programa de la PC sabe armar «pieza en la mano».
    @Published private(set) var pcSupportsHand = false
    private var reportSent = false
    @Published private(set) var pcStage = ""
    @Published private(set) var pcRemaining: Int?
    /// Versión de la app del iPhone guardada en la PC (0 si no hay).
    @Published private(set) var pcAppBuild = 0
    @Published private(set) var pcAppVersion = ""

    /// Build de esta app instalada.
    static let ownBuild: Int = {
        let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return Int(raw.filter(\.isNumber)) ?? 0
    }()
    static let ownVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

    var hasNewerAppOnPC: Bool { pcAppBuild > PCLink.ownBuild }
    @Published var manualAddress: String = UserDefaults.standard.string(forKey: "pcAddress") ?? "" {
        didSet { UserDefaults.standard.set(manualAddress, forKey: "pcAddress") }
    }

    /// Llega cada malla en vivo (mensaje completo del protocolo).
    var onMesh: ((Data) -> Void)?
    /// Se llama al quedar conectado (para reenviar el inicio si ya se está escaneando).
    var onConnected: (() -> Void)?

    private var enabled = false
    private var browser: NWBrowser?
    private var resolver: NWConnection?
    private var task: URLSessionWebSocketTask?
    private var downloadObservers: [String: NSKeyValueObservation] = [:]
    private lazy var urlSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private let lock = NSLock()
    private var connectedFlag = false
    private var inflight = 0
    private var retryWork: DispatchWorkItem?
    private var probes: [NWConnection] = []
    private var probeWork: DispatchWorkItem?

    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connectedFlag
    }

    // MARK: Encender / apagar

    func setEnabled(_ on: Bool) {
        enabled = on
        if on { connect() } else { disconnect(state: .off) }
    }

    func reconnect() {
        guard enabled else { return }
        disconnect(state: .searching)
        connect()
    }

    private func connect() {
        retryWork?.cancel()
        let manual = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty {
            open(address: manual)
        } else {
            browse()
        }
    }

    private func disconnect(state newState: State) {
        DispatchQueue.main.async { self.reportSent = false }
        retryWork?.cancel()
        cancelProbes()
        browser?.cancel(); browser = nil
        resolver?.cancel(); resolver = nil
        task?.cancel(with: .goingAway, reason: nil); task = nil
        lock.lock(); connectedFlag = false; inflight = 0; inflightBytes = 0; lock.unlock()
        DispatchQueue.main.async { self.state = newState }
    }

    private func scheduleRetry(_ message: String) {
        lock.lock(); connectedFlag = false; lock.unlock()
        DispatchQueue.main.async { self.state = .failed(message) }
        guard enabled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            self.task = nil
            self.connect()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: Descubrimiento (Bonjour)

    private func browse() {
        DispatchQueue.main.async { self.state = .searching }
        let b = NWBrowser(for: .bonjour(type: "_levanta._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.task == nil, self.resolver == nil, let first = results.first else { return }
            self.resolve(first.endpoint)
        }
        b.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.scheduleRetry("No se pudo buscar en la red local. Revisa el permiso de Red local.") }
        }
        browser = b
        b.start(queue: .main)
        // Primero (al mismo tiempo que Bonjour) se prueba la red propia de la PC: su zona Wi‑Fi «Levantamiento3D»,
        // donde la PC siempre es 192.168.137.1. También la PC conectada a la zona personal del iPhone (172.20.10.x).
        probeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.probeHotspots() }
        probeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    private func cancelProbes() {
        probeWork?.cancel(); probeWork = nil
        probes.forEach { $0.cancel() }
        probes.removeAll()
    }

    private func probeHotspots() {
        guard enabled, task == nil, resolver == nil, browser != nil else { return }
        var hosts = ["192.168.137.1"]
        hosts += (2...14).map { "172.20.10.\($0)" }
        var found = false
        for h in hosts {
            let c = NWConnection(host: NWEndpoint.Host(h), port: 8765, using: .tcp)
            c.stateUpdateHandler = { [weak self, weak c] st in
                guard let self, let c else { return }
                if case .ready = st, !found, self.task == nil {
                    found = true
                    self.cancelProbes()
                    self.browser?.cancel(); self.browser = nil
                    self.open(address: "\(h):8765")
                }
                if case .failed = st { c.cancel() }
            }
            probes.append(c)
            c.start(queue: .main)
        }
        // si ninguna respondió, se cancelan y se vuelve a intentar con el ciclo normal
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !found else { return }
            self.probes.forEach { $0.cancel() }
            self.probes.removeAll()
            // seguir buscando mientras no haya conexión
            let w = DispatchWorkItem { [weak self] in self?.probeHotspots() }
            self.probeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
        }
    }

    /// Conecta un momento al servicio para conocer su IP y puerto reales.
    private func resolve(_ endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let c = NWConnection(to: endpoint, using: params)
        resolver = c
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready:
                if case let .hostPort(host, port)? = c.currentPath?.remoteEndpoint {
                    var h = "\(host)"
                    if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
                    c.cancel()
                    self.resolver = nil
                    self.browser?.cancel(); self.browser = nil
                    self.open(address: "\(h):\(port.rawValue)")
                }
            case .failed, .cancelled:
                self.resolver = nil
            default:
                break
            }
        }
        c.start(queue: .main)
    }

    // MARK: WebSocket

    private func open(address: String) {
        cancelProbes()
        var addr = address
        if !addr.contains(":") { addr += ":8765" }
        guard let url = URL(string: "ws://\(addr)/ws") else {
            DispatchQueue.main.async { self.state = .failed("Dirección no válida: \(address)") }
            return
        }
        DispatchQueue.main.async { self.state = .connecting(addr) }
        let t = urlSession.webSocketTask(with: url)
        t.maximumMessageSize = 64 * 1024 * 1024
        task = t
        t.resume()
        receive(t)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task else { return }
        lock.lock(); connectedFlag = true; inflight = 0; inflightBytes = 0; lock.unlock()
        let addr = webSocketTask.originalRequest?.url?.host ?? "PC"
        DispatchQueue.main.async {
            self.state = .connected(addr)
            self.onConnected?()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === task else { return }
        scheduleRetry("Se perdió la conexión con la PC. Reintentando…")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task, let error else { return }
        scheduleRetry("Sin conexión con la PC (\(error.localizedDescription)). Reintentando…")
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .success(.data(let d)):
                self.handle(d)
                self.receive(t)
            case .success:
                self.receive(t)
            case .failure:
                break      // el delegado reporta el error y reintenta
            }
        }
    }

    private func handle(_ d: Data) {
        guard let u = FrameCodec.unpack(d) else { return }
        if u.kind == 10 {
            onMesh?(d)
        } else if u.kind == 11 {
            let frames = (u.header["cuadros"] as? NSNumber)?.intValue ?? 0
            let msg = u.header["mensaje"] as? String ?? ""
            let proc = (u.header["procesando"] as? NSNumber)?.boolValue ?? false
            let appBuild = (u.header["app_build"] as? NSNumber)?.intValue ?? 0
            let appVersion = u.header["app_version"] as? String ?? ""
            let prog = u.header["progreso"] as? [String: Any]
            let frac = (prog?["fraccion"] as? NSNumber)?.doubleValue
            let stage = prog?["etapa"] as? String ?? ""
            let rest = (prog?["restante_s"] as? NSNumber)?.intValue
            let freeGB = (u.header["libre_gb"] as? NSNumber)?.doubleValue
            let freeHours = (u.header["libre_horas"] as? NSNumber)?.doubleValue
            let diskFull = (u.header["disco_lleno"] as? NSNumber)?.boolValue ?? false
            let hand = (u.header["mano"] as? NSNumber)?.boolValue ?? false
            let takesReports = (u.header["diag"] as? NSNumber)?.boolValue ?? false
            DispatchQueue.main.async {
                // una vez por conexión, la PC se queda con el reporte (así Claude puede leerlo allí)
                if takesReports && !self.reportSent {
                    self.reportSent = true
                    self.sendReport()
                }
                self.pcSupportsHand = hand
                self.pcFreeGB = freeGB
                self.pcFreeHours = freeHours
                self.pcDiskFull = diskFull
                self.pcProgress = proc ? frac : nil
                self.pcStage = stage
                self.pcRemaining = rest
                self.pcFrames = frames
                self.pcMessage = msg
                self.pcProcessing = proc
                self.pcAppBuild = appBuild
                self.pcAppVersion = appVersion
            }
        }
    }

    // MARK: Modelos terminados en la PC (para Revisar 3D)

    struct PCModel: Identifiable, Hashable {
        let carpeta: String
        let nombre: String
        let fecha: String
        let version: Int
        let mb: Double
        /// La PC ya entrenó la vista foto-realista de este escaneo.
        let foto: Bool
        var id: String { carpeta }
    }

    /// http://ip:puerto de la PC conectada.
    var httpBase: URL? {
        guard isConnected, let u = task?.originalRequest?.url, let host = u.host else { return nil }
        return URL(string: "http://\(host):\(u.port ?? 8765)")
    }

    /// Página de la PC con la vista foto-realista de un escaneo.
    func photoViewURL(_ m: PCModel) -> URL? {
        guard let base = httpBase,
              let name = m.carpeta.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        return URL(string: base.absoluteString + "/web/foto.html?carpeta=" + name)
    }

    func fetchModels(_ done: @escaping ([PCModel]) -> Void) {
        guard let base = httpBase else { done([]); return }
        URLSession.shared.dataTask(with: base.appendingPathComponent("telefono/modelos.json")) { data, _, _ in
            var out: [PCModel] = []
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["modelos"] as? [[String: Any]] {
                for m in list {
                    guard let c = m["carpeta"] as? String else { continue }
                    out.append(PCModel(carpeta: c, nombre: m["nombre"] as? String ?? c, fecha: m["fecha"] as? String ?? "",
                                       version: (m["version"] as? NSNumber)?.intValue ?? 0,
                                       mb: (m["mb"] as? NSNumber)?.doubleValue ?? 0,
                                       foto: (m["foto"] as? Bool) ?? false))
                }
            }
            DispatchQueue.main.async { done(out) }
        }.resume()
    }

    // MARK: Escaneos de la PC (para "Mis escaneos")

    /// Un escaneo guardado en la PC, con su estado.
    struct PCScan: Identifiable, Hashable {
        let carpeta: String
        let nombre: String
        let fecha: String
        /// listo · preparando · procesando · escaneando · pendiente · error · solo_pc
        let estado: String
        let cuadros: Int
        let mb: Double
        let version: Int
        let progreso: Double?
        let etapa: String
        let motivo: String
        let miniatura: Bool
        /// Ya se puede abrir en Revisar 3D.
        let abrible: Bool
        let foto: Bool
        var id: String { carpeta }

        var model: PCModel? {
            guard abrible else { return nil }
            return PCModel(carpeta: carpeta, nombre: nombre, fecha: fecha, version: version, mb: mb, foto: foto)
        }

        var detail: String {
            switch estado {
            case "listo":
                return "\(fecha) · modelo listo · \(String(format: "%.0f", mb)) MB"
            case "preparando":
                return "\(fecha) · la PC lo está preparando para el iPhone…"
            case "procesando":
                let pct = Int((min(1, max(0, progreso ?? 0)) * 100).rounded())
                return etapa.isEmpty ? "Creando el modelo… \(pct) %" : "\(pct) % · \(etapa)"
            case "escaneando":
                return "Escaneando ahora · \(cuadros) cuadros"
            case "error":
                return motivo.isEmpty ? "No se pudo crear el modelo" : "No se pudo crear: \(motivo)"
            case "solo_pc":
                return "Modelo listo, pero muy pesado para el iPhone: revísalo en la PC"
            default:
                return "\(fecha) · \(cuadros) cuadros · falta crear el modelo en la PC"
            }
        }

        var icon: String {
            switch estado {
            case "listo": return "cube.fill"
            case "error": return "exclamationmark.triangle"
            case "solo_pc": return "desktopcomputer"
            default: return "clock"
            }
        }
    }

    // MARK: Solo para las capturas de pantalla de prueba (ver DemoMode): no se usa en la app normal.

    var demoScans: [PCScan]?

    func demoAppUpdate() {
        pcAppBuild = PCLink.ownBuild + 7
        pcAppVersion = "0.9.8"
    }

    func demoState(connected: Bool, frames: Int, processing: Bool, progress: Double?) {
        lock.lock(); connectedFlag = connected; lock.unlock()
        state = connected ? .connected("192.168.1.20:8765") : .searching
        pcFrames = frames
        pcSupportsHand = connected
        pcProcessing = processing
        pcProgress = progress
        pcStage = processing ? "Fusionando la profundidad" : ""
        pcRemaining = processing ? 340 : nil
        pcMessage = processing ? "Creando el modelo…" : ""
        pcFreeGB = 412
        pcFreeHours = 9.5
    }

    /// Todos los escaneos de la PC con su estado (la PC conectada es la que los guarda y los procesa).
    func fetchScans(_ done: @escaping ([PCScan]) -> Void) {
        if let demoScans { done(demoScans); return }
        guard let base = httpBase else { done([]); return }
        URLSession.shared.dataTask(with: base.appendingPathComponent("telefono/modelos.json")) { data, _, _ in
            var out: [PCScan] = []
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["escaneos"] as? [[String: Any]] {
                for m in list {
                    guard let c = m["carpeta"] as? String else { continue }
                    out.append(PCScan(carpeta: c,
                                      nombre: m["nombre"] as? String ?? c,
                                      fecha: m["fecha"] as? String ?? "",
                                      estado: m["estado"] as? String ?? "pendiente",
                                      cuadros: (m["cuadros"] as? NSNumber)?.intValue ?? 0,
                                      mb: (m["mb"] as? NSNumber)?.doubleValue ?? 0,
                                      version: (m["version"] as? NSNumber)?.intValue ?? 0,
                                      progreso: (m["progreso"] as? NSNumber)?.doubleValue,
                                      etapa: m["etapa"] as? String ?? "",
                                      motivo: m["motivo"] as? String ?? "",
                                      miniatura: (m["miniatura"] as? Bool) ?? false,
                                      abrible: (m["modelo"] as? Bool) ?? false,
                                      foto: (m["foto"] as? Bool) ?? false))
                }
            }
            DispatchQueue.main.async { done(out) }
        }.resume()
    }

    /// Miniatura (vista en planta) de un escaneo de la PC.
    func thumbnailURL(_ carpeta: String, version: Int) -> URL? {
        guard let base = httpBase,
              let name = carpeta.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: base.absoluteString + "/telefono/miniatura/" + name + "?v=\(version)")
    }

    /// Descarga (o toma del caché) el modelo USDZ terminado. Devuelve la ruta local.
    func downloadModel(_ m: PCModel, progress: @escaping (Double) -> Void, done: @escaping (URL?) -> Void) {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("modelos_pc", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(m.carpeta)_\(m.version).usdz")
        if FileManager.default.fileExists(atPath: dest.path) { done(dest); return }
        guard let base = httpBase,
              let name = m.carpeta.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: base.absoluteString + "/telefono/modelo/" + name) else { done(nil); return }
        let t = URLSession.shared.downloadTask(with: url) { tmp, resp, _ in
            var ok: URL?
            if let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 {
                // borrar versiones anteriores de este mismo escaneo
                if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for f in old where f.lastPathComponent.hasPrefix(m.carpeta + "_") { try? FileManager.default.removeItem(at: f) }
                }
                if (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil { ok = dest }
            }
            DispatchQueue.main.async {
                self.downloadObservers[m.carpeta] = nil
                done(ok)
            }
        }
        let obs = t.progress.observe(\.fractionCompleted) { p, _ in
            DispatchQueue.main.async { progress(p.fractionCompleted) }
        }
        downloadObservers[m.carpeta] = obs
        t.resume()
    }

    func fetchMeasures(_ carpeta: String, done: @escaping ([[String: Any]]) -> Void) {
        guard let base = httpBase,
              let name = carpeta.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: base.absoluteString + "/telefono/medidas/" + name) else { done([]); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            var list: [[String: Any]] = []
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                list = obj["medidas"] as? [[String: Any]] ?? []
            }
            DispatchQueue.main.async { done(list) }
        }.resume()
    }

    // MARK: Envío

    /// Envía un mensaje. Si la red va atrasada, descarta cuadros no clave para no acumular retraso.
    func send(_ data: Data, important: Bool) {
        lock.lock()
        guard connectedFlag, let t = task else { lock.unlock(); return }
        if !important && inflight > 8 { lock.unlock(); return }
        inflight += 1
        inflightBytes += data.count
        lock.unlock()
        let n = data.count
        t.send(.data(data)) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.inflight = max(0, self.inflight - 1)
            self.inflightBytes = max(0, self.inflightBytes - n)
            self.lock.unlock()
        }
    }

    private var inflightBytes = 0

    /// Bytes que aún no terminan de salir (las fotos de 12 MP pesan mucho más que un cuadro de profundidad).
    var backlogBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return inflightBytes
    }

    /// Mensajes que aún no terminan de salir (para no apilar fotos grandes si la red va lenta).
    var backlog: Int {
        lock.lock(); defer { lock.unlock() }
        return inflight
    }

    func sendStart(name: String, extra: [String: Any] = [:]) {
        var info: [String: Any] = ["nombre": name, "dispositivo": "iPhone",
                                   "sistema": ProcessInfo.processInfo.operatingSystemVersionString]
        info.merge(extra) { _, new in new }
        if let d = FrameCodec.pack(kind: 2, header: info) { send(d, important: true) }
    }

    /// Deja el reporte de la app en la PC (solo si el programa de la PC sabe recibirlo).
    func sendReport() {
        guard let d = FrameCodec.pack(kind: 8, header: [:], payload: [Data(Diag.shared.text().utf8)]) else { return }
        send(d, important: true)
    }

    /// Tirar lo que se iba mandando (se salió sin terminar).
    func sendDiscard() {
        if let d = FrameCodec.pack(kind: 4, header: [:]) { send(d, important: true) }
    }

    func sendEnd() {
        if let d = FrameCodec.pack(kind: 3, header: [:]) { send(d, important: true) }
    }
}
