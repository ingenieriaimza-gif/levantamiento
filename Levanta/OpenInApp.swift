import UIKit

/// Abre un archivo en otra app con el menú «Abrir en…» de iOS (por ejemplo, un STEP en eDrawings).
/// iOS no deja que una app abra a otra con un archivo sin que la persona la elija; este menú lista solo las apps que
/// dicen poder abrir ese tipo de archivo, así que eDrawings queda a un toque.
@MainActor
final class OpenInApp {
    static let shared = OpenInApp()
    private var controller: UIDocumentInteractionController?

    /// Devuelve false si no hay ninguna app instalada que pueda abrir el archivo (o no hay una pantalla donde mostrar el menú).
    func open(_ url: URL) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
              var top = window.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        guard let host = top.view else { return false }
        let dic = UIDocumentInteractionController(url: url)
        controller = dic                     // se conserva mientras el menú está en pantalla
        let anchor = CGRect(x: host.bounds.midX, y: host.bounds.maxY - 1, width: 1, height: 1)
        let shown = dic.presentOpenInMenu(from: anchor, in: host, animated: true)
        if !shown { controller = nil }
        return shown
    }
}
