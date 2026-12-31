import SwiftUI

/// Estilo común de la app: materiales del sistema, esquinas continuas, tipografía dinámica y un solo color de marca,
/// como en las apps de la cámara y de Medidas de iOS.
enum Theme {
    /// Ámbar de topografía: el color de marca (se usa como el amarillo de la cámara de iOS).
    static let accent = Color(red: 0.96, green: 0.66, blue: 0.13)
}

// MARK: - Superficies sobre la cámara

private struct HUDSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var visible = true

    func body(content: Content) -> some View {
        content
            .background {
                if visible {
                    shape.fill(.regularMaterial)
                        .transition(.opacity)
                }
            }
            .overlay {
                if visible {
                    shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                        .transition(.opacity)
                }
            }
    }
}

extension View {
    /// Panel flotante sobre la cámara: material del sistema, esquinas continuas y un borde finísimo.
    /// Con `visible: false` queda totalmente transparente (solo se ve lo que lleva adentro).
    func hudPanel(radius: CGFloat = 26, visible: Bool = true) -> some View {
        modifier(HUDSurface(shape: RoundedRectangle(cornerRadius: radius, style: .continuous), visible: visible))
    }

    /// Lo mismo en forma de cápsula (estados, avisos cortos).
    func hudCapsule() -> some View {
        modifier(HUDSurface(shape: Capsule(style: .continuous)))
    }
}

// MARK: - Botones

/// Botón principal sobre la cámara: cápsula ámbar con texto negro. Apagado se ve gris y legible (con el estilo
/// `borderedProminent` apagado salía negro sobre negro).
struct HUDProminentButtonStyle: ButtonStyle {
    /// `true`: ocupa todo el ancho disponible (panel inferior); `false`: se ajusta al texto.
    var fill = true

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        ProminentBody(configuration: configuration, fill: fill)
    }

    private struct ProminentBody: View {
        let configuration: ButtonStyleConfiguration
        let fill: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.headline)
                .foregroundStyle(isEnabled ? Color.black : Color.secondary)
                .padding(.horizontal, 22)
                .padding(.vertical, 8)
                .frame(maxWidth: fill ? CGFloat.infinity : nil, minHeight: 50)
                // con letra grande el botón crece a dos renglones en vez de apretar el texto
                .fixedSize(horizontal: false, vertical: true)
                .background(isEnabled ? Theme.accent : Color.white.opacity(0.12), in: Capsule(style: .continuous))
                .opacity(configuration.isPressed ? 0.8 : 1)
                .scaleEffect(configuration.isPressed ? 0.985 : 1)
                .animation(.snappy(duration: 0.15), value: configuration.isPressed)
        }
    }
}

/// Se encoge un poco al tocarlo (como los botones de iOS).
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// Botón redondo de material de 44 pt (el mínimo que pide Apple para tocar con comodidad).
struct HUDIconButtonStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        IconBody(configuration: configuration)
    }

    private struct IconBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
                .contentShape(Circle())
                .scaleEffect(configuration.isPressed ? 0.92 : 1)
                .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)
                .animation(.snappy(duration: 0.15), value: configuration.isPressed)
        }
    }
}

/// Botón redondo con su nombre debajo (Borrar, Guardar).
struct HUDRoundAction: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.14), in: Circle())
                Text(title)
                    .font(.caption2)
            }
            .opacity(isEnabled ? 1 : 0.35)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(title)
    }
}

/// Botón redondo para el panel minimizado (no hay panel detrás): de material, con su nombre debajo y una sombra que lo deja
/// leer sobre cualquier imagen. `active`: ámbar (por ejemplo, mientras se espera el toque que encuadra un objeto).
struct HUDFloatingAction: View {
    let title: String
    let symbol: String
    var active = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(active ? Color.black : Color.white)
                    .frame(width: 52, height: 52)
                    .background(active ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.regularMaterial), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.white)
                    .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
            }
            .opacity(isEnabled ? 1 : 0.35)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(title)
    }
}

/// El botón de grabar de la cámara de iOS: aro blanco y, adentro, un círculo rojo que se vuelve cuadrado al grabar.
struct RecordButton: View {
    let recording: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                // un velo oscuro muy ligero y una sombra: el aro blanco se sigue viendo sobre una pared clara
                // cuando el panel está minimizado y no hay nada detrás del botón
                Circle()
                    .fill(Color.black.opacity(0.18))
                    .frame(width: 76, height: 76)
                Circle()
                    .strokeBorder(Color.white, lineWidth: 4)
                    .frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: recording ? 8 : 29, style: .continuous)
                    .fill(Color.red)
                    .frame(width: recording ? 30 : 58, height: recording ? 30 : 58)
            }
            .shadow(color: Color.black.opacity(0.45), radius: 8, y: 2)
            .frame(width: 84, height: 84)
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.35)
            .animation(.snappy(duration: 0.25), value: recording)
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(recording ? "Detener escaneo" : "Iniciar escaneo")
    }
}

/// Asa del panel inferior (como la de las hojas de iOS): tocarla o arrastrarla hacia abajo lo minimiza y hacia arriba
/// lo extiende. Solo ocupa una franja chica en el centro, para no tapar los toques sobre la cámara.
struct PanelGrabber: View {
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Image(systemName: expanded ? "chevron.compact.down" : "chevron.compact.up")
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(Color.white.opacity(expanded ? 0.55 : 0.9))
            .shadow(color: Color.black.opacity(expanded ? 0 : 0.45), radius: 3)
            .frame(width: 140, height: 30)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onEnded { value in
                        if expanded && value.translation.height > 16 { toggle() }
                        if !expanded && value.translation.height < -16 { toggle() }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(expanded ? "Minimizar el panel" : "Mostrar el panel")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, toggle)
    }
}

// MARK: - Avisos

/// Aviso breve sobre la cámara: ícono de color y texto en un panel de material (como los avisos de iOS).
struct HUDNotice: View {
    let text: String
    let symbol: String
    var tint: Color = .yellow
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .padding(.vertical, -9)
                        .padding(.horizontal, -8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cerrar aviso")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, onDismiss == nil ? 14 : 6)
        .padding(.vertical, 9)
        .hudPanel(radius: 18)
        .accessibilityElement(children: .contain)
    }
}

/// Aviso de calor o de memoria del sistema (ver `SystemHealth`).
struct HealthBanner: View {
    @ObservedObject var health: SystemHealth

    var body: some View {
        VStack(spacing: 0) {
            if let n = health.notice {
                HUDNotice(text: n.text, symbol: n.symbol, tint: n.critical ? .red : .orange)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.28), value: health.notice)
    }
}

// MARK: - Renglón de dato

/// Renglón «título — valor» de una lista, como en Ajustes. Con valores largos (`stacked`) o con la letra de accesibilidad
/// el valor va debajo del título, para que no se parta a media palabra.
struct InfoRow: View {
    let title: String
    let value: String
    var stacked = false
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, _ value: String, stacked: Bool = false) {
        self.title = title
        self.value = value
        self.stacked = stacked
    }

    var body: some View {
        if stacked || typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(value).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            LabeledContent(title, value: value)
        }
    }
}

// MARK: - Nombres legibles de los archivos

/// Los archivos se llaman `Escaneo_2026-12-26_10-42-11_normal.step` o `RGBD_2026-12-26_09-15-02_parte1de2.zip`;
/// en las listas se muestran como «Escaneo del 26 dic, 10:42» (el nombre real se conserva al compartir).
enum ScanName {
    private static let parser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    private static let shown: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.setLocalizedDateFormatFromTemplate("d MMM HH:mm")
        return f
    }()

    private static func parts(_ url: URL) -> [String] {
        url.deletingPathExtension().lastPathComponent.split(separator: "_").map(String.init)
    }

    /// Título corto; si el nombre no sigue el patrón de la app se muestra tal cual (sin la extensión).
    static func title(_ url: URL) -> String {
        let p = parts(url)
        guard p.count >= 3, p[0] == "Escaneo" || p[0] == "RGBD",
              let date = parser.date(from: p[1] + "_" + p[2]) else {
            return url.deletingPathExtension().lastPathComponent
        }
        return "Escaneo del " + shown.string(from: date)
    }

    /// Lo que distingue a un archivo de otros del mismo escaneo: el nivel de detalle del modelo o la parte del paquete.
    static func extra(_ url: URL) -> String? {
        let p = parts(url)
        guard p.count >= 4 else { return nil }
        switch p[3] {
        case "ligero": return "Ligero"
        case "normal": return "Normal"
        case "detallado": return "Detallado"
        case "objeto": return "Objeto (máximo detalle)"
        default:
            // parte1de3 → "parte 1 de 3"
            if p[3].hasPrefix("parte") {
                let nums = p[3].dropFirst(5).components(separatedBy: "de")
                if nums.count == 2, !nums[0].isEmpty, !nums[1].isEmpty { return "parte \(nums[0]) de \(nums[1])" }
            }
            return nil
        }
    }
}
