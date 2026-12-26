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

    func body(content: Content) -> some View {
        content
            .background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
    }
}

extension View {
    /// Panel flotante sobre la cámara: material del sistema, esquinas continuas y un borde finísimo.
    func hudPanel(radius: CGFloat = 26) -> some View {
        modifier(HUDSurface(shape: RoundedRectangle(cornerRadius: radius, style: .continuous)))
    }

    /// Lo mismo en forma de cápsula (estados, avisos cortos).
    func hudCapsule() -> some View {
        modifier(HUDSurface(shape: Capsule(style: .continuous)))
    }
}

// MARK: - Botones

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

/// El botón de grabar de la cámara de iOS: aro blanco y, adentro, un círculo rojo que se vuelve cuadrado al grabar.
struct RecordButton: View {
    let recording: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white, lineWidth: 4)
                    .frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: recording ? 8 : 29, style: .continuous)
                    .fill(Color.red)
                    .frame(width: recording ? 30 : 58, height: recording ? 30 : 58)
            }
            .frame(width: 84, height: 84)
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.35)
            .animation(.snappy(duration: 0.25), value: recording)
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(recording ? "Detener escaneo" : "Iniciar escaneo")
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
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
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
