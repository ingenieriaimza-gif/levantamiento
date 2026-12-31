#!/usr/bin/env python3
"""
«Pieza en la mano»: el iPhone queda fijo (cámara frontal TrueDepth) y la pieza se gira con las manos.

Aquí se separa la pieza en cada toma (quitando manos y fondo), se calcula cuánto giró respecto a lo ya armado
(registro 3D, forma y color) y se escribe un escaneo equivalente «pieza quieta, cámara que se mueve», que después
procesa procesar_rgbd.py como cualquier otro, dejando solo el objeto.

Uso (lo llama el programa): python3 -I objeto_mano.py <carpeta> --salida <out> [opciones de procesar_rgbd]
"""
import json
import os
import shutil
import sys
import threading
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np
import open3d as o3d

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

reg = o3d.pipelines.registration
CV = np.diag([1.0, -1.0, -1.0, 1.0])            # cámara ARKit <-> OpenCV/Open3D
# cámara de la primera toma en el mundo: la imagen del sensor viene acostada; con el iPhone vertical,
# «arriba» es la izquierda de la imagen
PRIMERA = np.array([[0, 1, 0, 0], [-1, 0, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]], float)


def avance(f, texto):
    print(f"@@PROGRESO {f:.4f}|{texto}", flush=True)       # el mismo formato que lee el programa


def mascara_piel(bgr):
    """Píxeles color piel (las manos). Se exige algo de saturación para no confundir piezas blancas o grises."""
    ycc = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb)
    hsv = cv2.cvtColor(bgr, cv2.COLOR_BGR2HSV)
    m = ((ycc[..., 1] > 137) & (ycc[..., 1] < 180) & (ycc[..., 2] > 75) & (ycc[..., 2] < 130)
         & (hsv[..., 1] > 50) & (hsv[..., 2] > 40))
    m = m.astype(np.uint8)
    m = cv2.morphologyEx(m, cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    return cv2.dilate(m, np.ones((7, 7), np.uint8)) > 0


def mascara_pieza(depth_m, piel, cerca=0.15, lejos=0.55):
    """La pieza: lo más cercano y grande en el centro de la imagen que no es mano ni fondo."""
    h, w = depth_m.shape
    valido = (depth_m > cerca) & (depth_m < lejos) & ~piel
    centro = valido[h // 5: h - h // 5, w // 5: w - w // 5]
    if centro.sum() < 300:
        return None
    zc = float(np.percentile(depth_m[h // 5: h - h // 5, w // 5: w - w // 5][centro], 30))
    m = (valido & (depth_m > zc - 0.10) & (depth_m < zc + 0.14)).astype(np.uint8)
    # cortar los bordes donde la profundidad salta (puntos volando entre la pieza y lo de atrás)
    d = depth_m.astype(np.float32)
    salto = cv2.dilate(d, np.ones((3, 3), np.uint8)) - cv2.erode(d, np.ones((3, 3), np.uint8))
    m[salto > 0.015] = 0
    n, etiq, est, cen = cv2.connectedComponentsWithStats(m, 8)
    if n <= 1:
        return None
    mitad = np.array([w / 2, h / 2])
    peso = [est[i, cv2.CC_STAT_AREA] / (1.0 + 3.0 * np.linalg.norm((cen[i] - mitad) / mitad) ** 2)
            for i in range(1, n)]
    mejor = 1 + int(np.argmax(peso))
    if est[mejor, cv2.CC_STAT_AREA] < 400:
        return None
    # la mano puede partir la pieza en dos: se suman los otros pedazos grandes pegados en la imagen
    base = (etiq == mejor).astype(np.uint8)
    junto = cv2.dilate(base, np.ones((41, 41), np.uint8)) > 0
    for i in range(1, n):
        if i != mejor and est[i, cv2.CC_STAT_AREA] > 0.08 * est[mejor, cv2.CC_STAT_AREA] and junto[etiq == i].any():
            base[etiq == i] = 1
    return base > 0


def nube_de(depth_m, mask, bgr, K, voxel):
    v, u = np.nonzero(mask)
    z = depth_m[v, u]
    fx, fy, cx, cy = K
    P = np.c_[(u - cx) * z / fx, (v - cy) * z / fy, z]
    pc = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(P))
    pc.colors = o3d.utility.Vector3dVector(bgr[v, u][:, ::-1] / 255.0)
    pc = pc.voxel_down_sample(voxel)
    if len(pc.points) > 50:
        pc, _ = pc.remove_statistical_outlier(20, 2.0)
    pc.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=voxel * 5, max_nn=30))
    pc.orient_normals_towards_camera_location(np.zeros(3))
    return pc


def _icp(nueva, modelo, inicial):
    """Ajusta la toma al modelo, de grueso a fino. Devuelve (matriz, ajuste, error)."""
    T = inicial
    for dist, it in ((0.02, 30), (0.008, 30), (0.004, 30)):
        r = reg.registration_icp(nueva, modelo, dist, T,
                                 reg.TransformationEstimationPointToPlane(reg.TukeyLoss(k=dist / 2)),
                                 reg.ICPConvergenceCriteria(max_iteration=it))
        T = r.transformation
    # el color (rayas, orillas, tornillos) desempata donde la forma sola resbala
    try:
        rc = reg.registration_colored_icp(nueva, modelo, 0.004, T,
                                          reg.TransformationEstimationForColoredICP(lambda_geometric=0.9),
                                          reg.ICPConvergenceCriteria(max_iteration=30))
        if rc.fitness > 0.2:
            T = rc.transformation
    except RuntimeError:
        pass
    e = reg.evaluate_registration(nueva, modelo, 0.004, T)
    return T, e.fitness, e.inlier_rmse


def _fpfh(pc, voxel):
    return reg.compute_fpfh_feature(pc, o3d.geometry.KDTreeSearchParamHybrid(radius=voxel * 5, max_nn=100))


def _buscar(nueva, modelo, voxel):
    """Cuando se perdió el hilo (giro brusco o la mano tapó mucho): búsqueda desde cero."""
    a, b = nueva.voxel_down_sample(voxel * 2), modelo.voxel_down_sample(voxel * 2)
    r = reg.registration_ransac_based_on_feature_matching(
        a, b, _fpfh(a, voxel * 2), _fpfh(b, voxel * 2), True, voxel * 3,
        reg.TransformationEstimationPointToPoint(False), 3,
        [reg.CorrespondenceCheckerBasedOnEdgeLength(0.9), reg.CorrespondenceCheckerBasedOnDistance(voxel * 3)],
        reg.RANSACConvergenceCriteria(60000, 0.999))
    return r.transformation


def rasgos(bgr, depth_m, mask, K, sift):
    """Detalles visibles de la pieza (marcas, tornillos, orillas) con su posición 3D en la cámara OpenCV."""
    dh, dw = depth_m.shape
    gris = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
    m = cv2.resize(mask.astype(np.uint8), (gris.shape[1], gris.shape[0]), interpolation=cv2.INTER_NEAREST)
    x, y, bw, bh = cv2.boundingRect(m)                          # solo el recorte de la pieza: mucho más rápido
    x0, y0, x1, y1 = max(x - 32, 0), max(y - 32, 0), x + bw + 32, y + bh + 32
    kp, des = sift.detectAndCompute(gris[y0:y1, x0:x1], m[y0:y1, x0:x1]) if bw and bh else ((), None)
    if des is None or not len(kp):
        return np.zeros((0, 3)), np.zeros((0, 128), np.float32)
    p = np.array([k.pt for k in kp]) + (x0, y0)
    sx, sy = dw / gris.shape[1], dh / gris.shape[0]
    u, v = (p[:, 0] + 0.5) * sx - 0.5, (p[:, 1] + 0.5) * sy - 0.5
    ui, vi = np.clip(np.rint(u).astype(int), 0, dw - 1), np.clip(np.rint(v).astype(int), 0, dh - 1)
    z = depth_m[vi, ui]
    ok = mask[vi, ui] & (z > 0)
    fx, fy, cx, cy = K
    P = np.c_[(u - cx) * z / fx, (v - cy) * z / fy, z]
    return P[ok], des[ok]


def _rigida(a, b):
    ca, cb = a.mean(0), b.mean(0)
    U, _, Vt = np.linalg.svd((a - ca).T @ (b - cb))
    R = Vt.T @ np.diag([1, 1, np.sign(np.linalg.det(Vt.T @ U.T))]) @ U.T
    T = np.eye(4)
    T[:3, :3], T[:3, 3] = R, cb - R @ ca
    return T


def por_rasgos(P, des, banco_P, banco_des, rng, tol=0.004):
    """Giro de la toma según los detalles que ya se conocen. Devuelve (matriz o None, cuántos coinciden)."""
    if len(P) < 6 or len(banco_P) < 6:
        return None, 0
    pares = cv2.BFMatcher(cv2.NORM_L2).knnMatch(des, banco_des, k=2)
    buenos = [p[0] for p in pares if len(p) == 2 and p[0].distance < 0.85 * p[1].distance]
    if len(buenos) < 6:
        return None, 0
    a = P[[m.queryIdx for m in buenos]]
    b = banco_P[[m.trainIdx for m in buenos]]
    mejor = np.zeros(len(a), bool)
    for _ in range(800):
        i = rng.choice(len(a), 3, replace=False)
        T = _rigida(a[i], b[i])
        dentro = np.linalg.norm(a @ T[:3, :3].T + T[:3, 3] - b, axis=1) < tol
        if dentro.sum() > mejor.sum():
            mejor = dentro
    if mejor.sum() < 6:
        return None, int(mejor.sum())
    T = _rigida(a[mejor], b[mejor])
    dentro = np.linalg.norm(a @ T[:3, :3].T + T[:3, 3] - b, axis=1) < tol
    if dentro.sum() >= 6:
        T = _rigida(a[dentro], b[dentro])
    return T, int(dentro.sum())


def _tapar(depth_m, mask, mancha, origen, escala, K, coef):
    """Bajo una cinta negra la cámara casi no mide y quedaba un hueco: se completa con el plano de la pieza que la
    rodea. Solo si ahí sí se midió algo a esa altura: un agujero de verdad (se ve el fondo) no se tapa."""
    dh, dw = depth_m.shape
    fx, fy, cx, cy = K
    vv, uu = np.nonzero(cv2.dilate(mancha.astype(np.uint8), np.ones((5, 5), np.uint8)))
    u = np.clip(np.rint((uu + origen[0] + 0.5) * escala[0] - 0.5).astype(int), 0, dw - 1)
    v = np.clip(np.rint((vv + origen[1] + 0.5) * escala[1] - 0.5).astype(int), 0, dh - 1)
    u, v = np.unique(np.stack([u, v]), axis=1)
    inv = coef[0] * (u - cx) / fx + coef[1] * (v - cy) / fy + coef[2]
    plano = 1.0 / np.maximum(inv, 1e-3)
    z = depth_m[v, u]
    medido = z > 0
    if medido.mean() < 0.15 or abs(np.median(z[medido] - plano[medido])) > 0.006:
        return
    falta = ~medido
    depth_m[v[falta], u[falta]] = plano[falta]
    mask[v[falta], u[falta]] = True


def cintas(bgr, depth_m, mask, K, rellenar=False):
    """Centro 3D (cámara OpenCV) de cada cintita o punto oscuro pegado en la pieza clara."""
    dh, dw = depth_m.shape
    gris = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
    h, w = gris.shape
    # la cinta negra casi no devuelve profundidad y deja huecos en la máscara: se rellenan
    llena = cv2.morphologyEx(mask.astype(np.uint8), cv2.MORPH_CLOSE, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (15, 15)))
    dentro = cv2.resize(llena, (w, h), interpolation=cv2.INTER_NEAREST) > 0
    lado = max(31, (w // 16) | 1)
    # oscuro comparado con lo que lo rodea (así no depende de la luz)
    peso = cv2.boxFilter(dentro.astype(np.float32), -1, (lado, lado))
    media = cv2.boxFilter(gris.astype(np.float32) * dentro, -1, (lado, lado)) / np.maximum(peso, 1e-3)
    oscuro = (dentro & (gris < media * 0.6)).astype(np.uint8)
    oscuro = cv2.morphologyEx(oscuro, cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    n, etiquetas, st, _ = cv2.connectedComponentsWithStats(oscuro, 8)
    fx, fy, cx, cy = K
    sx, sy = dw / w, dh / h
    salida = []
    for i in range(1, n):
        x, y, bw, bh, area = st[i]
        if area < w * h * 3e-5 or area > w * h * 6e-3:
            continue
        r = max(4, int(0.25 * max(bw, bh)))
        x0, y0, x1, y1 = max(x - r, 0), max(y - r, 0), min(x + bw + r, w), min(y + bh + r, h)
        m = (etiquetas[y0:y1, x0:x1] == i).astype(np.uint8)
        cont = cv2.findContours(m, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)[0]
        (_, _), (rw, rh), _ = cv2.minAreaRect(cont[0])
        if area < 0.55 * (rw + 1) * (rh + 1) or max(rw, rh) > 6 * (min(rw, rh) + 1):
            continue                        # manchas irregulares, rayas y orillas no son cintas
        anillo = (cv2.dilate(m, np.ones((2 * r + 1, 2 * r + 1), np.uint8)) > 0) & (cv2.dilate(m, np.ones((3, 3), np.uint8)) == 0)
        entero = anillo.sum()
        anillo &= dentro[y0:y1, x0:x1] & (oscuro[y0:y1, x0:x1] == 0)
        if anillo.sum() < 0.9 * entero:
            continue                        # en la orilla se ve a medias y su centro sale corrido
        av, au = np.nonzero(anillo)
        if len(au) < 12:
            continue
        # la cinta negra casi no devuelve profundidad: se toma de la pieza clara que la rodea (un plano)
        u = (au + x0 + 0.5) * sx - 0.5
        v = (av + y0 + 0.5) * sy - 0.5
        z = depth_m[np.clip(np.rint(v).astype(int), 0, dh - 1), np.clip(np.rint(u).astype(int), 0, dw - 1)]
        ok = z > 0
        if ok.sum() < 10:
            continue
        ok &= np.abs(z - np.median(z[ok])) < 0.015
        if ok.sum() < 10:
            continue
        A = np.c_[(u[ok] - cx) / fx, (v[ok] - cy) / fy, np.ones(ok.sum())]
        coef = np.linalg.lstsq(A, 1.0 / z[ok], rcond=None)[0]        # plano: 1/z es lineal en la imagen
        vv, uu = np.nonzero(m)
        cu, cv_ = (uu.mean() + x0 + 0.5) * sx - 0.5, (vv.mean() + y0 + 0.5) * sy - 0.5
        rayo = np.array([(cu - cx) / fx, (cv_ - cy) / fy, 1.0])
        normal = np.array([coef[0], coef[1], coef[2]])           # del plano 1/z = n·rayo
        if abs(normal @ rayo) / (np.linalg.norm(normal) * np.linalg.norm(rayo) + 1e-9) < 0.4:
            continue                        # vista casi de canto: centro poco fiable
        inv = float(rayo @ coef)
        if 1.0 < inv < 10.0:
            salida.append(rayo / inv)
            if rellenar:
                _tapar(depth_m, mask, (etiquetas[y0:y1, x0:x1] == i), (x0, y0), (sx, sy), K, coef)
    return np.array(salida).reshape(-1, 3)


def _parejas(A, mapa, tol):
    """Para cada cinta vista (ya movida), la más cercana del mapa sin repetir."""
    D = np.linalg.norm(A[:, None] - mapa[None], axis=2)
    j = D.argmin(1)
    d = D[np.arange(len(A)), j]
    ok = (d < tol) & (D.argmin(0)[j] == np.arange(len(A)))
    return np.nonzero(ok)[0], j[ok], d[ok]


def _ajustar(P, mapa, T, tol=0.006):
    for _ in range(4):
        a, b, d = _parejas(P @ T[:3, :3].T + T[:3, 3], mapa, tol)
        if len(a) < 3:
            return T, 0, 1.0
        T = _rigida(P[a], mapa[b])
    a, b, d = _parejas(P @ T[:3, :3].T + T[:3, 3], mapa, 0.0045)
    return T, len(a), float(np.sqrt((d ** 2).mean())) if len(d) else 1.0


def _hipotesis(P, mapa, tp, tm, cuantas=200):
    """Para cada terna vista/mapa calcula su giro y cuenta cuántas cintas quedan en su sitio; todas de una vez
    (una por una en Python era lo que más tardaba con muchas cintas). Devuelve las mejores, de más a menos."""
    if not len(tp):
        return []
    a, b = P[tp], mapa[tm]
    ca, cb = a.mean(1), b.mean(1)
    U, _, Vt = np.linalg.svd(np.swapaxes(a - ca[:, None], 1, 2) @ (b - cb[:, None]))
    V, Ut = np.swapaxes(Vt, 1, 2), np.swapaxes(U, 1, 2)
    V[:, :, 2] *= np.sign(np.linalg.det(V @ Ut))[:, None]
    R = V @ Ut
    t = cb - np.einsum("nij,nj->ni", R, ca)
    Q = (np.einsum("nij,mj->nmi", R, P) + t[:, None]).astype(np.float32)
    mp = mapa.astype(np.float32)
    n2 = (mp ** 2).sum(1)
    votos = np.zeros(len(R), int)
    for i in range(0, len(R), 512):                     # por partes, para no pedir demasiada memoria
        q = Q[i:i + 512].reshape(-1, 3)
        d2 = (q ** 2).sum(1)[:, None] - 2 * q @ mp.T + n2
        votos[i:i + 512] = (d2.min(1) < 0.006 ** 2).reshape(-1, len(P)).sum(1)
    mejores = [i for i in np.argsort(-votos, kind="stable")[:cuantas] if votos[i] >= 4]
    salida = []
    for i in mejores:
        T = np.eye(4)
        T[:3, :3], T[:3, 3] = R[i], t[i]
        salida.append(T)
    return salida


def por_cintas(P, mapa, previa, rng, sirve):
    """Giro de la toma por la posición de las cintas. sirve(T) dice si la forma de la pieza también coincide.
    Devuelve (matriz o None, cuántas cintas coinciden)."""
    if len(P) < 3 or len(mapa) < 3:
        return None, 0
    # 1) casi donde estaba: se emparejan por cercanía
    T, n, e = _ajustar(P, mapa, previa, 0.012)
    if n >= 4 and e < 0.003 and sirve(T):
        return T, n
    if len(P) < 4 or len(mapa) < 4:
        return None, 0
    # 2) desde cero: tres cintas con las mismas distancias entre sí que tres del mapa
    D = np.linalg.norm(mapa[:, None] - mapa[None], axis=2)
    dp = np.linalg.norm(P[:, None] - P[None], axis=2)
    ternas_p, ternas_m = [], []
    for _ in range(60):
        i, j, k = rng.choice(len(P), 3, replace=False)
        if min(dp[i, j], dp[i, k], dp[j, k]) < 0.015:
            continue
        a, b = np.nonzero(np.abs(D - dp[i, j]) < 0.004)
        if not len(a):
            continue
        tercero = (np.abs(D[a] - dp[i, k]) < 0.004) & (np.abs(D[b] - dp[j, k]) < 0.004)
        filas, c = np.nonzero(tercero)
        if len(filas) > 300:
            sel = rng.choice(len(filas), 300, replace=False)
            filas, c = filas[sel], c[sel]
        ternas_p += [(i, j, k)] * len(filas)
        ternas_m += list(zip(a[filas], b[filas], c))
    candidatos = _hipotesis(P, mapa, np.array(ternas_p, int), np.array(ternas_m, int))
    probados = []
    for Th in candidatos:
        if any(np.abs(Th - x).max() < 0.03 for x in probados):
            continue
        probados.append(Th)
        T, n, e = _ajustar(P, mapa, Th)
        if n >= 4 and e < 0.003 and n >= 0.4 * len(P) and sirve(T):
            return T, n
        if len(probados) >= 12:
            break
    return None, 0


# los 26 lados desde los que conviene haber visto la pieza (caras, aristas y esquinas de un cubo)
LADOS = np.array([(x, y, z) for x in (-1, 0, 1) for y in (-1, 0, 1) for z in (-1, 0, 1) if x or y or z], float)
LADOS /= np.linalg.norm(LADOS, axis=1, keepdims=True)


def guia_giro(vistas, centro, T, meta=None, camara="front", saltados=()):
    """Qué lados de la pieza ya vio la cámara y qué giro copiar para ver el que sigue.

    vistas: matrices cámara->pieza de las tomas que encajaron; T: la actual; meta: el lado que ya se estaba pidiendo.
    Supone el iPhone parado (vertical): la imagen del sensor viene acostada (arriba = -x de la cámara).
    Para la pantalla de la PC: «vista» lleva la pieza (ejes del visor en vivo) a como se ve hoy, «giro» es lo que
    falta girarla y, con la cámara frontal, todo se enseña en espejo."""
    d = np.array([V[:3, 3] - centro for V in vistas])          # hacia la cámara, visto desde la pieza
    d /= np.linalg.norm(d, axis=1, keepdims=True)
    visto = (LADOS @ d.T).max(1) > np.cos(np.radians(40))
    espejo = camara != "back"
    R = T[:3, :3]
    A = np.array([[0.0, 1.0 if espejo else -1.0, 0.0], [-1.0, 0.0, 0.0], [0.0, 0.0, -1.0]])   # cámara -> pantalla
    S = np.diag([-1.0 if espejo else 1.0, 1.0, 1.0])
    M = (PRIMERA @ CV)[:3, :3]                                  # pieza -> ejes del visor en vivo
    g = {"porciento": int(100 * visto.sum() // len(visto)), "meta": None, "espejo": espejo, "listo": False,
         "vista": (S @ A @ R.T @ M.T).round(5).tolist(), "giro": np.eye(3).tolist(), "lado": None}
    if visto.all():
        g.update(titulo="¡Listo!", texto="Ya se vieron todos los lados: puedes terminar.", listo=True)
        return g
    ahora = T[:3, 3] - centro
    ahora /= np.linalg.norm(ahora)
    if meta is None or visto[meta]:                             # se sigue pidiendo el mismo hasta que se vea
        libres = ~visto
        libres[[i for i in saltados if not visto[i]]] = False
        if not libres.any():
            libres = ~visto
        meta = int(np.argmax(np.where(libres, LADOS @ ahora, -2.0)))
    v = R.T @ LADOS[meta]                                       # dónde está hoy ese lado, en la cámara
    n = np.array([0.0, 0.0, -1.0])                              # hacia el teléfono
    eje = np.cross(v, n)
    seno, coseno = float(np.linalg.norm(eje)), float(v @ n)
    eje = eje / seno if seno > 1e-6 else np.array([-1.0, 0.0, 0.0])      # justo atrás: girar sobre la vertical
    K = np.array([[0, -eje[2], eje[1]], [eje[2], 0, -eje[0]], [-eje[1], eje[0], 0]])
    ang = np.arctan2(seno, coseno)
    Q = np.eye(3) + np.sin(ang) * K + (1 - np.cos(ang)) * (K @ K)
    g["giro"] = (S @ A @ Q @ A.T @ S).round(5).tolist()
    g["lado"] = (M @ LADOS[meta]).round(4).tolist()
    arriba = float(-v[0])
    derecha = float(v[1] if espejo else -v[1])                  # la derecha de la persona
    if coseno > 0.8:
        titulo, texto = "Así, quieta", "Así: sostenla un momento."
    elif coseno < -0.6:
        titulo = "Dale media vuelta"
        texto = ("Dale media vuelta poco a poco: falta la cara que ahora te ve a ti." if espejo
                 else "Dale media vuelta poco a poco: falta la cara contraria al teléfono.")
    elif abs(derecha) >= abs(arriba):
        lado = "derecho" if derecha > 0 else "izquierdo"
        titulo, texto = f"Muéstrame su lado {lado}", f"Gírala para que el teléfono vea su lado {lado}."
    else:
        lado = "arriba" if arriba > 0 else "abajo"
        titulo, texto = f"Muéstrame {lado}", f"Inclínala para que el teléfono vea la parte de {lado}."
    if g["porciento"] >= 85:
        texto = "Ya casi está (puedes terminar). " + texto
    g.update(meta=meta, titulo=titulo, texto=texto)
    return g


class Seguidor:
    """Va armando la pieza toma por toma: primero la orienta con los detalles visibles y luego afina con la forma.
    Lo usan la vista en vivo (mientras mueves la pieza) y la creación del modelo final."""

    def __init__(self, voxel=0.002):
        o3d.utility.random.seed(7)
        self.voxel = voxel
        self.vivo = False                   # en la vista en vivo no se puede tardar buscando en cada toma
        self.rng = np.random.default_rng(7)
        self.sift = cv2.SIFT_create(nfeatures=600, contrastThreshold=0.02)
        self.modelo, self.ultima = None, np.eye(4)
        self.banco_P, self.banco_des = np.zeros((0, 3)), np.zeros((0, 128), np.float32)
        self.claves = []                    # giros de las tomas guardadas para reconocer
        self.mapa = np.zeros((0, 3))        # dónde está cada cinta en la pieza
        self.veces = np.zeros(0)            # en cuántas tomas se ha visto
        self.vistas = []
        self.meta, self.seguidas_perdidas = None, 0
        self.meta_desde, self.saltados = 0, []
        self.encajadas = self.con_rasgos = self.buscadas = self.perdidas = 0

    def preparar(self, fr, bgr, depth_m):
        """Separa la pieza de manos y fondo. Devuelve (nube, detalles, máscara, piel) o None."""
        dh, dw = depth_m.shape
        chica = cv2.resize(bgr, (dw, dh), interpolation=cv2.INTER_AREA)
        piel = mascara_piel(chica)
        m = mascara_pieza(depth_m, piel)
        if m is None:
            return None
        sx, sy = dw / float(fr["w"]), dh / float(fr["h"])
        K = (fr["fx"] * sx, fr["fy"] * sy, (fr["cx"] + 0.5) * sx - 0.5, (fr["cy"] + 0.5) * sy - 0.5)
        P, des = rasgos(bgr, depth_m, m, K, self.sift)
        puntos = cintas(bgr, depth_m, m, K, rellenar=True)      # completa depth_m y m: va antes de la nube
        return nube_de(depth_m, m, chica, K, self.voxel), (P, des, puntos), m, piel

    def guia(self, camara="front"):
        """Avance por lados y qué hacer ahora; None antes de la primera toma."""
        if not self.vistas:
            return None
        caja = self.modelo.get_axis_aligned_bounding_box()
        # un lado que no se logra en mucho rato (lo tapan los dedos): se pide otro y se regresa después
        if self.meta is not None and self.encajadas - self.meta_desde > 60:
            self.saltados = (self.saltados + [self.meta])[-6:]
            self.meta = None
        g = guia_giro([T for _, T in self.vistas], caja.get_center(), self.ultima, self.meta, camara, self.saltados)
        if g["meta"] != self.meta:
            self.meta, self.meta_desde = g["meta"], self.encajadas
        g["perdida"] = self.seguidas_perdidas >= 3
        if g["perdida"]:
            g.update(titulo="Regresa despacio", texto="Me perdí: regresa despacio a como estaba hace un momento.",
                     listo=False)
        M = PRIMERA @ CV
        g["centro"] = (M[:3, :3] @ caja.get_center() + M[:3, 3]).round(4).tolist()
        g["radio"] = round(float(np.linalg.norm(caja.get_extent())) / 2, 4)
        return g

    def agregar(self, pc, detalle):
        """Matriz cámara (OpenCV) -> pieza de esta toma, o None si no encajó."""
        if pc is None or len(pc.points) < 200:
            return None
        P, des, puntos = detalle
        modelo, voxel = self.modelo, self.voxel
        nueva_clave = False
        if modelo is None:
            modelo, T, nueva_clave = o3d.geometry.PointCloud(pc), np.eye(4), True
        else:
            # primero las cintas pegadas (todas iguales: se reconocen por las distancias entre ellas)
            def sirve(T):
                e = reg.evaluate_registration(pc, modelo, 0.005, T)
                return e.fitness > 0.45 and e.inlier_rmse < 0.0032
            Tc, nc = por_cintas(puntos, self.mapa, self.ultima, self.rng, sirve)
            Tr, n = (Tc, 8) if Tc is not None else (None, 0)
            if Tr is None:
                # con los detalles de las últimas tomas; si no alcanza, con todas (volvió a una cara ya vista)
                Tr, n = por_rasgos(P, des, self.banco_P[-2500:], self.banco_des[-2500:], self.rng)
                if n < 10 and len(self.banco_P) > 2500:
                    paso = max(1, len(self.banco_P) // 6000)
                    Tr2, n2 = por_rasgos(P, des, self.banco_P[::paso], self.banco_des[::paso], self.rng)
                    if n2 > n:
                        Tr, n = Tr2, n2
                # con muchas cintas a la vista, un parecido de detalles que no las respeta es un engaño
                if Tr is not None and len(puntos) >= 5 and len(self.mapa) >= 8:
                    Q = puntos @ Tr[:3, :3].T + Tr[:3, 3]
                    if (np.linalg.norm(Q[:, None] - self.mapa[None], axis=2).min(1) < 0.007).sum() < 3:
                        Tr, n = None, 0
            if Tc is not None and nc >= 5:
                T = Tc                      # con cintas de sobra, ellas mandan: la forma «resbala» y acumula error
                self.con_rasgos += 1
            elif Tr is not None and n >= 8:
                # la forma solo corrige un poco: en una superficie lisa «resbala»
                r = reg.registration_icp(pc, modelo, 0.004, Tr,
                                         reg.TransformationEstimationPointToPlane(reg.TukeyLoss(k=0.002)),
                                         reg.ICPConvergenceCriteria(max_iteration=20))
                d = np.linalg.inv(Tr) @ r.transformation
                c = np.asarray(pc.points).mean(0)
                T = r.transformation if np.linalg.norm(d[:3, :3] @ c + d[:3, 3] - c) < 0.003 else Tr
                self.con_rasgos += 1
            else:
                T, ajuste, error = _icp(pc, modelo, self.ultima)
                # en una racha perdida, la búsqueda desde cero (muy lenta) solo de vez en cuando
                toca = self.perdidas % 6 == 0 if self.vivo else (
                    self.seguidas_perdidas < 3 or self.seguidas_perdidas % 5 == 0)
                if (ajuste < 0.6 or error > 0.0025) and toca:
                    self.buscadas += 1
                    T2, a2, e2 = _icp(pc, modelo, _buscar(pc, modelo, voxel))
                    if a2 > max(ajuste, 0.65) and e2 <= 0.0022:
                        T, ajuste, error = T2, a2, e2
                if ajuste < 0.55 or error > 0.0026:
                    self.perdidas += 1
                    self.seguidas_perdidas += 1
                    return None
            e = reg.evaluate_registration(pc, modelo, 0.004, T)
            nueva_clave = e.fitness < 0.93 or not self.claves or np.arccos(np.clip(
                (np.trace(self.claves[-1][:3, :3].T @ T[:3, :3]) - 1) / 2, -1, 1)) > np.radians(8)
            modelo += o3d.geometry.PointCloud(pc).transform(T)
            modelo = modelo.voxel_down_sample(voxel)
        self.modelo, self.ultima = modelo, T
        self.encajadas += 1
        self.seguidas_perdidas = 0
        self._anotar_cintas(puntos, T)
        self.vistas.append((puntos, T))     # para repartir el error entre todas al final
        if nueva_clave and len(P):
            self.claves.append(T)
            self.banco_P = np.vstack([self.banco_P, P @ T[:3, :3].T + T[:3, 3]])
            self.banco_des = np.vstack([self.banco_des, des])
        return T

    def _anotar_cintas(self, puntos, T):
        """Suma al mapa las cintas de una toma bien acomodada y afina las ya conocidas."""
        if not len(puntos):
            return
        Q = puntos @ T[:3, :3].T + T[:3, 3]
        nuevas = np.ones(len(Q), bool)
        if len(self.mapa):
            a, b, _ = _parejas(Q, self.mapa, 0.006)
            # si casi ninguna de las vistas es conocida habiendo mapa, el giro es dudoso: no se anota nada
            if len(Q) >= 6 and len(self.mapa) >= 8 and len(a) < 2:
                return
            self.veces[b] += 1
            self.mapa[b] += (Q[a] - self.mapa[b]) / np.minimum(self.veces[b], 10)[:, None]
            nuevas = np.linalg.norm(Q[:, None] - self.mapa[None], axis=2).min(1) > 0.011
        self.mapa = np.vstack([self.mapa, Q[nuevas]])
        self.veces = np.r_[self.veces, np.ones(nuevas.sum())]

    def ajuste_global(self, vueltas=30):
        """Con todas las tomas a la vez: mueve cintas y giros hasta que coincidan entre sí (quita el error que se
        va sumando toma tras toma). Devuelve los giros en el mismo orden en que encajaron."""
        giros = [T for _, T in self.vistas]
        mapa = self.mapa.copy()
        if len(mapa) < 6:
            return giros
        for v in range(vueltas):
            tol = 0.012 if v < vueltas // 3 else 0.006 if v < 2 * vueltas // 3 else 0.0035
            suma, cuenta = np.zeros_like(mapa), np.zeros(len(mapa))
            for k, (P, _) in enumerate(self.vistas):
                if len(P) < 4:
                    continue
                a, b, _d = _parejas(P @ giros[k][:3, :3].T + giros[k][:3, 3], mapa, tol)
                if len(a) < 4:
                    continue
                if k:                       # la primera toma fija la orientación de la pieza
                    giros[k] = _rigida(P[a], mapa[b])
                np.add.at(suma, b, P[a] @ giros[k][:3, :3].T + giros[k][:3, 3])
                np.add.at(cuenta, b, 1)
            mapa[cuenta > 0] = suma[cuenta > 0] / cuenta[cuenta > 0][:, None]
        self.mapa = mapa
        return giros

    def pocas_marcas(self):
        return self.encajadas > 15 and self.con_rasgos < 0.5 * (self.encajadas - 1)


def pose_mundo(T):
    """Cámara (ARKit) en el mundo de la pieza: primera toma orientada, luego lo que giró."""
    return PRIMERA @ CV @ T @ CV


AVISO_MARCAS = ("La pieza tiene pocos detalles visibles. Pégale pedacitos de cinta de colores o hazle rayas "
                "con plumón, en varias caras.")


def en_paralelo(funcion, cosas):
    """Como map(), usando todos los núcleos y sin juntar en memoria más que unas cuantas tomas a la vez."""
    hilos = max(1, os.cpu_count() or 1)
    antes = cv2.getNumThreads()
    cv2.setNumThreads(1)                        # el reparto es por toma: que OpenCV no lance hilos encima
    try:
        with ThreadPoolExecutor(hilos) as ex:
            cola = deque()
            for c in cosas:
                cola.append(ex.submit(funcion, c))
                if len(cola) >= 2 * hilos:
                    yield cola.popleft().result()
            while cola:
                yield cola.popleft().result()
    finally:
        cv2.setNumThreads(antes)


def preparar(carpeta, voxel=0.002):
    """Crea <carpeta>/mano_procesado (escaneo equivalente con la pieza quieta) y devuelve su ruta."""
    with open(os.path.join(carpeta, "meta.json"), encoding="utf-8") as f:
        meta = json.load(f)
    dw, dh = int(meta["depthWidth"]), int(meta["depthHeight"])
    escala = 0.0001 if meta.get("depthUnits") == "0.1mm" else 0.001
    cuadros = []
    with open(os.path.join(carpeta, "frames.jsonl"), encoding="utf-8") as f:
        for linea in f:
            if linea.strip():
                cuadros.append(json.loads(linea))
    if len(cuadros) < 10:
        raise ValueError("Muy pocas tomas: gira la pieza más tiempo frente al iPhone.")
    cuadros = cuadros[:: max(1, len(cuadros) // 360)]

    seg = Seguidor(voxel)
    poses, datos = {}, {}
    utiles, t_seguir, inicio = 0, 0.0, time.time()
    propio = threading.local()                  # cada hilo con su buscador de detalles

    def alistar(fr):
        """Lo que se puede hacer con cada toma por separado: leerla, separar la pieza y buscar sus detalles."""
        nombre = os.path.join(carpeta, "frames", f"{int(fr['i']):06d}")
        bgr = cv2.imread(nombre + ".jpg", cv2.IMREAD_COLOR)
        d = np.fromfile(nombre + ".depth", dtype="<u2")
        if bgr is None or d.size != dw * dh:
            return None
        d = d.reshape(dh, dw).astype(np.float32) * escala
        if not hasattr(propio, "seg"):
            propio.seg = Seguidor(voxel)
        listo = propio.seg.preparar(fr, bgr, d)
        return None if listo is None else (bgr, d, listo)

    for k, (fr, hecho) in enumerate(zip(cuadros, en_paralelo(alistar, cuadros))):
        if hecho is None:
            continue
        bgr, d, listo = hecho
        utiles += 1
        pc, detalle, m, piel = listo
        t0 = time.time()
        T = seg.agregar(pc, detalle)
        t_seguir += time.time() - t0
        if T is not None:
            poses[k] = T
            datos[k] = (fr, bgr, d, m, piel)
        if k % 5 == 0:
            avance(0.40 * k / len(cuadros), f"Armando los giros ({k + 1} de {len(cuadros)})")
    modelo = seg.modelo
    avance(0.41, "Ajustando todos los giros entre sí")
    for k, T in zip(list(poses), seg.ajuste_global()):
        poses[k] = T
    print(f"Pieza en la mano: {len(poses)} de {utiles} tomas encajaron ({seg.con_rasgos} por marcas visibles, "
          f"{seg.buscadas} se buscaron desde cero)", flush=True)
    print(f"Tiempos: {time.time() - inicio:.0f} s en total, {t_seguir:.0f} s siguiendo el giro, "
          f"{len(seg.mapa)} cintas reconocidas, {os.cpu_count()} núcleos", flush=True)
    if len(poses) < 10:
        raise ValueError("No se pudo seguir el giro de la pieza. Gírala más despacio, que ocupe buena parte de la "
                         "pantalla y tápala lo menos posible con los dedos.")
    if seg.pocas_marcas():
        # sin detalles, los giros salen mal y el modelo sería falso: mejor decirlo que entregarlo
        raise ValueError(AVISO_MARCAS + " Después escanéala otra vez.")

    sal = os.path.join(carpeta, "mano_procesado")
    shutil.rmtree(sal, ignore_errors=True)
    os.makedirs(os.path.join(sal, "frames"))
    def guardar(item):
        n, (k, T) = item
        fr, bgr, d, m, piel = datos[k]
        nombre = os.path.join(sal, "frames", f"{n:06d}")
        np.where(m, np.clip(d * 1000 + 0.5, 0, 65535), 0).astype("<u2").tofile(nombre + ".depth")
        np.full((dh, dw), 2, np.uint8).tofile(nombre + ".conf")
        # las manos se rellenan con lo de alrededor para que no se «pinten» sobre la pieza
        mano = cv2.resize(piel.astype(np.uint8), (bgr.shape[1] // 2, bgr.shape[0] // 2), interpolation=cv2.INTER_NEAREST)
        chica = cv2.resize(bgr, (mano.shape[1], mano.shape[0]), interpolation=cv2.INTER_AREA)
        if mano.any():
            relleno = cv2.resize(cv2.inpaint(chica, mano, 5, cv2.INPAINT_TELEA), (bgr.shape[1], bgr.shape[0]))
            grande = cv2.resize(mano, (bgr.shape[1], bgr.shape[0]), interpolation=cv2.INTER_NEAREST) > 0
            bgr[grande] = relleno[grande]
        ok, enc = cv2.imencode(".jpg", bgr, [cv2.IMWRITE_JPEG_QUALITY, 92])
        enc.tofile(nombre + ".jpg")
        Tw = pose_mundo(T)
        return (json.dumps({"i": n, "t": fr.get("t", n), "fx": fr["fx"], "fy": fr["fy"], "cx": fr["cx"],
                                  "cy": fr["cy"], "w": fr["w"], "h": fr["h"], "T": Tw.T.ravel().tolist(), "kf": True}))

    lineas = list(en_paralelo(guardar, list(enumerate(sorted(poses.items())))))
    with open(os.path.join(sal, "frames.jsonl"), "w", encoding="utf-8") as f:
        f.write("\n".join(lineas) + "\n")
    meta2 = dict(meta, depthUnits="mm", format="levanta-rgbd")
    with open(os.path.join(sal, "meta.json"), "w", encoding="utf-8") as f:
        json.dump(meta2, f)
    # caja del objeto (mundo de la pieza), con margen: «solo objeto»
    P = np.asarray(modelo.points)
    W = (PRIMERA @ CV)
    P = P @ W[:3, :3].T + W[:3, 3]
    lo, hi = np.percentile(P, 0.2, axis=0), np.percentile(P, 99.8, axis=0)
    with open(os.path.join(sal, "zonas.json"), "w", encoding="utf-8") as f:
        json.dump({"zonas": [{"id": "mano", "nombre": "Pieza", "apoyo": False, "centro": ((lo + hi) / 2).tolist(),
                              "medio": ((hi - lo) / 2 + 0.015).tolist()}], "solo": True}, f)
    return sal


def preparar_o_reusar(carpeta):
    """El giro se calcula una sola vez: la nube lo deja guardado y la malla lo aprovecha."""
    sal = os.path.join(carpeta, "mano_procesado")
    marca, cuadros = os.path.join(sal, "listo"), os.path.join(carpeta, "frames.jsonl")
    if os.path.exists(marca) and os.path.getmtime(marca) >= os.path.getmtime(cuadros):
        print("Los giros ya estaban calculados: se aprovechan.", flush=True)
        return sal
    sal = preparar(carpeta)
    with open(os.path.join(sal, "listo"), "w") as f:
        f.write("ok")
    return sal


def main():
    carpeta, resto = sys.argv[1], sys.argv[2:]
    try:
        sal = preparar_o_reusar(carpeta)
    except (ValueError, OSError, KeyError) as e:
        print(f"ERROR: {e}", flush=True)
        return 2
    # mismas opciones que un escaneo normal, con vóxel de pieza y sin corregir deriva (las poses ya son exactas)
    for k in ("--voxel", "--lecturas"):
        if k in resto:
            i = resto.index(k)
            del resto[i:i + 2]
    # las orillas de la pieza ya vienen recortadas toma por toma: quitar más abría huecos enormes
    os.environ["LEVANTA_ORILLAS"] = os.environ.get("LEVANTA_ORILLAS", "0")
    os.environ["LEVANTA_AVANCE_BASE"] = "0.42"      # la barra sigue desde donde quedó, no vuelve a cero
    sys.argv = ["procesar_rgbd.py", sal, "--voxel", "0.002", "--lecturas", "3", "--sin-alinear"] + resto
    import procesar_rgbd
    return procesar_rgbd.main()


if __name__ == "__main__":
    sys.exit(main())
