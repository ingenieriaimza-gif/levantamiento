"""Dejar solo el objeto encuadrado: recorta a su caja y quita el piso o la mesa donde está apoyado."""
import numpy as np
import open3d as o3d


def quitar_apoyo(mesh, centro, medio, holgura=0.005):
    """Quita la superficie de apoyo: el plano (casi) horizontal, bajo el centro de la caja, que llega hasta sus
    orillas (las caras del propio objeto no llegan, porque la caja lleva margen). El plano se ajusta, así que puede
    estar un poco inclinado. Devuelve (malla, altura del apoyo o None)."""
    F, V = np.asarray(mesh.triangles), np.asarray(mesh.vertices)
    if len(F) == 0:
        return mesh, None
    mesh.compute_triangle_normals()
    N = np.asarray(mesh.triangle_normals)
    cen = V[F].mean(1)
    plano = (N[:, 1] > 0.9) & (cen[:, 1] < centro[1])
    orilla = (np.abs(cen[:, 0] - centro[0]) > medio[0] - 0.012) | (np.abs(cen[:, 2] - centro[2]) > medio[2] - 0.012)
    q = cen[plano & orilla]
    if len(q) < 30:
        return mesh, None
    # altura más repetida (rebanadas de 3 mm) y ajuste de un plano a lo que está cerca de ella
    k = np.round(q[:, 1] / 0.003).astype(np.int64)
    valores, cuantos = np.unique(k, return_counts=True)
    y0 = valores[cuantos.argmax()] * 0.003
    coef = np.array([0.0, 0.0, y0])
    A = np.c_[q[:, 0], q[:, 2], np.ones(len(q))]
    for tol in (0.008, 0.005, 0.004):
        cerca = np.abs(q[:, 1] - A @ coef) < tol
        if cerca.sum() < 20:
            break
        coef = np.linalg.lstsq(A[cerca], q[cerca, 1], rcond=None)[0]
    altura = cen[:, 1] - np.c_[cen[:, 0], cen[:, 2], np.ones(len(cen))] @ coef
    limpia = o3d.geometry.TriangleMesh(mesh)
    limpia.remove_triangles_by_mask(altura < holgura)
    limpia.remove_unreferenced_vertices()
    if len(limpia.triangles) == 0:
        return mesh, None
    # quitar los restos sueltos que deja el borde del piso
    ids, n, _ = limpia.cluster_connected_triangles()
    ids, n = np.asarray(ids), np.asarray(n)
    limpia.remove_triangles_by_mask(n[ids] < max(50, 0.05 * n.max()))
    limpia.remove_unreferenced_vertices()
    return limpia, float(coef @ [centro[0], centro[2], 1.0])


def solo_objetos(mesh, zonas):
    """La malla con solo los objetos encuadrados (cada caja recortada y sin su apoyo); None si no queda nada."""
    total = o3d.geometry.TriangleMesh()
    F, V = np.asarray(mesh.triangles), np.asarray(mesh.vertices)
    if len(F) == 0:
        return None
    cen = V[F].mean(1)
    tomado = np.zeros(len(F), bool)          # dos cajas encimadas no repiten triángulos
    for z in zonas:
        c, h = np.asarray(z["centro"], float), np.asarray(z["medio"], float)
        dentro = (np.abs(cen - c) <= h).all(1) & ~tomado
        if not dentro.any():
            continue
        tomado |= dentro
        parte = o3d.geometry.TriangleMesh(mesh)
        parte.remove_triangles_by_mask(~dentro)
        parte.remove_unreferenced_vertices()
        # «pieza en la mano»: no hay mesa que quitar (la cara plana de abajo es de la propia pieza)
        total += parte if z.get("apoyo") is False else quitar_apoyo(parte, c, h)[0]
    if len(total.triangles) == 0:
        return None
    total.compute_vertex_normals()
    return total
