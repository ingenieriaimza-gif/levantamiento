#!/usr/bin/env python3
"""
Texturizado fotográfico: pega las fotos de los cuadros RGB-D sobre la malla fusionada.

Para cada triángulo se elige la foto que lo ve mejor (de frente, de cerca, nítida y sin
obstrucciones), se suavizan las elecciones entre vecinos para reducir costuras, se recortan las
zonas usadas de cada foto y se empaquetan en páginas de textura (atlas). Exporta:
  modelo_texturizado.glb          glTF binario, metros, Y arriba (visores, web, Blender)
  obj/modelo_texturizado.obj      OBJ + MTL + JPG, metros, Z arriba
"""
import io
import math
import os
import time

import cv2
import numpy as np
import open3d as o3d

ARKIT_TO_CV = np.diag([1.0, -1.0, -1.0, 1.0])


def _log(msg):
    print(msg, flush=True)


# Ajustes del texturizado (se pueden cambiar con variables de entorno para pruebas)
MARGEN_ORILLA = int(os.environ.get("LEVANTA_MARGEN_ORILLA", "2"))        # celdas del z-buffer alrededor de un salto
PESO_ORILLA = float(os.environ.get("LEVANTA_PESO_ORILLA", "0.25"))
ESTRICTO = os.environ.get("LEVANTA_VISIBLE_ESTRICTO", "1") == "1"
LAMBDA_VECINOS = float(os.environ.get("LEVANTA_LAMBDA_VECINOS", "0.3"))
RAZON_MIN = float(os.environ.get("LEVANTA_RAZON_MIN", "0.3"))

# avance (0–1) de esta etapa; procesar_rgbd lo conecta a la barra del programa
AVANCE = None


def _avance(f, texto):
    if AVANCE is not None:
        AVANCE(f, texto)


def _face_adjacency(F):
    """Pares de caras que comparten arista."""
    e = np.concatenate([F[:, [0, 1]], F[:, [1, 2]], F[:, [2, 0]]])
    e.sort(axis=1)
    fid = np.tile(np.arange(len(F)), 3)
    key = e[:, 0].astype(np.int64) * (int(F.max()) + 1) + e[:, 1]
    order = np.argsort(key, kind="stable")
    k, f = key[order], fid[order]
    same = k[1:] == k[:-1]
    return np.stack([f[:-1][same], f[1:][same]], 1)


def _shelf_pack(sizes, page):
    """Empaqueta rectángulos (w, h) en páginas de page×page. Devuelve (página, x, y) por rectángulo."""
    order = sorted(range(len(sizes)), key=lambda i: -sizes[i][1])
    out = [None] * len(sizes)
    pg, x, y, shelf_h = 0, 0, 0, 0
    for i in order:
        w, h = sizes[i]
        if x + w > page:
            x, y, shelf_h = 0, y + shelf_h, 0
        if y + h > page:
            pg, x, y, shelf_h = pg + 1, 0, 0, 0
        out[i] = (pg, x, y)
        x += w
        shelf_h = max(shelf_h, h)
    return out, pg + 1


def _acomodar(tam, tsc, page_size, max_paginas=None):
    """Acomoda los parches (tam[n,2] píxeles de foto, tsc[n] escala de cada uno) en páginas de textura.
    Si no caben en `max_paginas` (tope según la memoria de la PC: en un espacio grande, 0.2 mm por píxel serían
    decenas de gigas de imagen), baja el detalle de TODA la textura por igual hasta que quepan.
    Devuelve (tsc, tamaño de cada parche, lugar [página, x, y], número de páginas)."""
    tsc = np.asarray(tsc, float).copy()
    factor = 1.0
    paginas0 = None
    for _ in range(8):
        csize = np.maximum(1, np.round(tam * tsc[:, None]).astype(int))
        place, n_pages = _shelf_pack([tuple(x) for x in csize.tolist()], page_size)
        if paginas0 is None:
            paginas0 = n_pages
        if not max_paginas or n_pages <= max_paginas:
            break
        f_ = math.sqrt(max_paginas / float(n_pages)) * 0.96
        factor *= f_
        tsc = (tsc * f_).clip(0.02, 1.0)
    if factor < 1.0:
        _log(f"  textura ajustada a la memoria de esta PC: de {paginas0} a {n_pages} páginas de {page_size}² "
             f"(detalle de las fotos al {factor * 100:.0f} %)")
    return tsc, csize, np.array(place, int).reshape(-1, 3), n_pages


def texture_mesh(mesh, frames, out_dir, dmax=3.0, target_triangles=700_000,
                 page_size=4096, zbuf_scale=2, smooth_iters=20, to_z_up=None, scale=1.0,
                 harmonize=True, texture_scale=1.0, consume=False, comparar=None, max_paginas=None,
                 avance_ck=None, origen_mm=None):
    """
    mesh: TriangleMesh de Open3D en el mundo de ARKit (Y arriba, metros).
    frames: lista de cuadros (dicts con jpg, fx, fy, cx, cy, w, h, T) como en procesar_rgbd.
    to_z_up: matriz 4×4 opcional para el OBJ (Z arriba).
    origen_mm: punto (ya en mm, Z arriba) que queda en el origen del FBX; None = centro y piso de la propia malla.
    """
    t0 = time.time()
    _avance(0.0, "Simplificando la malla para las fotos")
    # consume=True: la malla es solo para esto y se puede soltar (ahorra memoria con mallas grandes)
    m = mesh if consume else o3d.geometry.TriangleMesh(mesh)
    del mesh
    if len(m.triangles) > target_triangles:
        from paralelo import simplificar
        m = simplificar(m, target_triangles, log=_log)       # todos los núcleos
    m.remove_degenerate_triangles()
    m.remove_unreferenced_vertices()
    m.compute_triangle_normals()
    V = np.asarray(m.vertices)
    F = np.asarray(m.triangles)
    N = np.asarray(m.triangle_normals)
    VC = np.asarray(m.vertex_colors) if m.has_vertex_colors() else np.full((len(V), 3), 0.6)
    C = V[F].mean(1)
    nF = len(F)
    _log(f"Texturizado: {nF:,} triángulos, {len(frames)} fotos candidatas")

    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(m))

    K = len(frames)
    NCAND = int(os.environ.get("LEVANTA_NCAND", "6"))       # se guardan las mejores fotos de cada triángulo
    cand_score = np.zeros((nF, NCAND), np.float32)
    cand_frame = np.full((nF, NCAND), -1, np.int32)
    proj_cache = {}

    _avance(0.38, "Revisando la nitidez de las fotos")
    def _nitidez(fr):
        g = cv2.imread(fr["jpg"], cv2.IMREAD_REDUCED_GRAYSCALE_2)       # media resolución, decodifica rápido
        if g is None:
            return 0
        g = cv2.resize(g, (960, max(1, int(round(960 * g.shape[0] / g.shape[1])))), interpolation=cv2.INTER_AREA)
        return cv2.Laplacian(g, cv2.CV_64F).var()           # a un mismo tamaño: comparable entre fotos de 2 MP y 12 MP
    from concurrent.futures import ThreadPoolExecutor as _TP
    from paralelo import nucleos as _nuc
    with _TP(max_workers=_nuc()) as ex:
        sharp = np.array(list(ex.map(_nitidez, frames)))
    # la nitidez pesa fuerte: una foto movida casi nunca gana si hay otra nítida
    sharp_w = np.clip((sharp / (np.median(sharp) + 1e-9)) ** 1.5, 0.1, 2.5)

    zbuf_scale0 = zbuf_scale

    def _evaluar(k):
        """Qué triángulos ve bien la foto k y con qué puntaje (corre en varios hilos a la vez)."""
        fr = frames[k]
        w, h = int(fr["w"]), int(fr["h"])
        fx, fy, cx, cy = fr["fx"], fr["fy"], fr["cx"], fr["cy"]
        Tc = np.array(fr["T"], float).reshape(4, 4).T @ ARKIT_TO_CV      # cámara (CV) -> mundo
        R, t = Tc[:3, :3], Tc[:3, 3]

        # z-buffer reducido desde esta cámara
        zbuf_scale = max(zbuf_scale0, int(round(w / 960.0)))       # fotos de 12 MP: mismo costo que las de 2 MP
        zw, zh = w // zbuf_scale, h // zbuf_scale
        uu, vv = np.meshgrid(np.arange(zw), np.arange(zh))
        uf = (uu + 0.5) * zbuf_scale - 0.5
        vf = (vv + 0.5) * zbuf_scale - 0.5
        dcam = np.stack([(uf - cx) / fx, (vf - cy) / fy, np.ones_like(uf)], -1).reshape(-1, 3)
        dw_ = dcam @ R.T
        rays = np.concatenate([np.broadcast_to(t, dw_.shape), dw_], 1).astype(np.float32)
        zbuf = scene.cast_rays(o3d.core.Tensor(rays))["t_hit"].numpy().reshape(zh, zw)
        # orillas de oclusión (saltos de profundidad): ahí un error de milímetros en la posición de la foto
        # pinta el tubo sobre la pared de atrás, o la pared sobre el tubo. Se evita usar esa franja.
        zf = np.where(np.isfinite(zbuf), zbuf, 50.0).astype(np.float32)
        k3 = np.ones((3, 3), np.uint8)
        zmin = cv2.erode(zf, k3)
        salto = (cv2.dilate(zf, k3) - zmin) > np.maximum(0.03, 0.03 * zmin)
        orilla = cv2.dilate(salto.astype(np.uint8), np.ones((2 * MARGEN_ORILLA + 1,) * 2, np.uint8)) > 0

        # proyección de centroides
        Pc = (C - t) @ R
        z = Pc[:, 2]
        with np.errstate(divide="ignore", invalid="ignore"):
            u = fx * Pc[:, 0] / z + cx
            v = fy * Pc[:, 1] / z + cy
        margin = 3
        ok = (z > 0.15) & (z < dmax) & (u > margin) & (u < w - 1 - margin) & (v > margin) & (v < h - 1 - margin)
        idx = np.nonzero(ok)[0]
        if len(idx) == 0:
            return None
        zu = np.clip(((u[idx] + 0.5) / zbuf_scale - 0.5).round().astype(int), 0, zw - 1)
        zv = np.clip(((v[idx] + 0.5) / zbuf_scale - 0.5).round().astype(int), 0, zh - 1)
        zb = zbuf[zv, zu]
        vis = np.abs(zb - z[idx]) < np.maximum(0.012, 0.012 * z[idx])
        idx = idx[vis]
        if len(idx) == 0:
            return None
        # vértices dentro de la imagen y visibles (sin tubos u objetos delante)
        Pv = (V[F[idx]].reshape(-1, 3) - t) @ R
        zvv = Pv[:, 2]
        with np.errstate(divide="ignore", invalid="ignore"):
            uv_u = fx * Pv[:, 0] / zvv + cx
            uv_v = fy * Pv[:, 1] / zvv + cy
        inside = (zvv > 0.1) & (uv_u > 1) & (uv_u < w - 2) & (uv_v > 1) & (uv_v < h - 2)
        qu = np.clip(np.nan_to_num((uv_u + 0.5) / zbuf_scale - 0.5).round().astype(int), 0, zw - 1)
        qv = np.clip(np.nan_to_num((uv_v + 0.5) / zbuf_scale - 0.5).round().astype(int), 0, zh - 1)
        vz = zbuf[qv, qu]
        nvis = (np.abs(vz - zvv) < np.maximum(0.012, 0.01 * np.abs(zvv))).reshape(-1, 3).sum(1)
        en_orilla = orilla[qv, qu].reshape(-1, 3).any(1)
        inside = inside.reshape(-1, 3).all(1)
        idx = idx[inside]
        nvis = nvis[inside]
        en_orilla = en_orilla[inside]
        if len(idx) == 0:
            return None
        view = C[idx] - t
        dist = np.linalg.norm(view, axis=1)
        cosang = np.abs(np.sum(N[idx] * view, 1)) / dist
        # de frente, cerca, y lejos del borde de la foto (menos distorsión)
        edge = np.minimum.reduce([u[idx], w - u[idx], v[idx], h - v[idx]]) / (0.5 * min(w, h))
        score = (cosang ** 2) / (dist ** 1.5) * sharp_w[k] * np.clip(edge, 0.25, 1.0) * (w / 1920.0) ** 0.7
        # Vértices tapados: con los 3 visibles la foto vale completa; si no, baja mucho, pero NO se descarta:
        # en un lugar con muchas cosas (repisas, ropa, herramienta) hay triángulos que ninguna foto ve completos,
        # y descartarlos los dejaba sin foto (solo color plano). Así se usa la mejor que haya como último recurso.
        if ESTRICTO:
            score = score * np.array([1e-4, 0.01, 0.25, 1.0], np.float32)[nvis]
        else:
            score = np.where(nvis == 3, score, score * 0.02)
        score = np.where(en_orilla, score * PESO_ORILLA, score)
        return idx, score.astype(np.float32)

    from concurrent.futures import ThreadPoolExecutor
    from paralelo import nucleos
    # avance guardado: qué fotos ven cada triángulo (lo más tardado de esta etapa). Vale solo para esta misma
    # malla y estas mismas fotos (se comprueba con una firma).
    firma = [int(nF), int(K), int(NCAND), int(F.sum() % 1_000_000_007), round(float(V.sum()), 3),
             round(float(sum(float(np.sum(fr["T"])) for fr in frames)), 4)]
    k_ini = 0
    previo = avance_ck.cargar("fotos_candidatas") if avance_ck is not None else None
    if previo and previo[0].get("firma") == firma and previo[1].get("cand_score", np.zeros(0)).shape == cand_score.shape:
        cand_score, cand_frame = previo[1]["cand_score"], previo[1]["cand_frame"]
        k_ini = int(previo[0].get("hechas", 0))
        _log(f"  se continúa donde se quedó: {k_ini} de {K} fotos ya estaban revisadas")
    del previo
    t_ck = time.time()
    # varias fotos a la vez (el trazado de rayos y numpy sueltan el candado de Python)
    with ThreadPoolExecutor(max_workers=min(12, nucleos())) as ex:
        for k, res in enumerate(ex.map(_evaluar, range(k_ini, K)), start=k_ini):
            if res is not None:
                idx, score = res
                # entra si supera a la peor de las guardadas para ese triángulo
                peor = cand_score[idx].argmin(1)
                entra = score > cand_score[idx, peor]
                cand_score[idx[entra], peor[entra]] = score[entra]
                cand_frame[idx[entra], peor[entra]] = k
            if k % 5 == 0:
                _avance(0.40 + 0.22 * (k + 1) / K, f"Eligiendo la mejor foto para cada zona ({k + 1} de {K})")
            if (k + 1) % 50 == 0:
                _log(f"  {k + 1}/{K} fotos evaluadas ({time.time() - t0:.0f} s)")
            # cada ~4 minutos (y al final) se guarda lo revisado
            if avance_ck is not None and (k == K - 1 or time.time() - t_ck > 240):
                t_ck = time.time()
                avance_ck.guardar("fotos_candidatas", f"fotos revisadas: {k + 1} de {K}",
                                  datos={"firma": firma, "hechas": k + 1},
                                  cand_score=cand_score, cand_frame=cand_frame)

    o = np.argsort(-cand_score, axis=1)
    cand_score = np.take_along_axis(cand_score, o, 1)
    cand_frame = np.take_along_axis(cand_frame, o, 1)
    best_score, best_frame = cand_score[:, 0].astype(np.float64), cand_frame[:, 0].copy()
    second_frame = cand_frame[:, 1].copy()
    labels = best_frame.copy()
    _log(f"  con foto: {(labels >= 0).mean() * 100:.1f} % de los triángulos")

    # Zonas grandes con una sola foto: cada triángulo escoge, entre sus mejores fotos, la que también usan
    # sus vecinos, siempre que esa foto lo vea casi igual de bien. Menos uniones = menos costuras y líneas
    # que no se quiebran al pasar de una foto a otra.
    _avance(0.62, "Uniendo zonas con la misma foto")
    adj = _face_adjacency(F)
    a, b = adj[:, 0], adj[:, 1]
    with np.errstate(divide="ignore", invalid="ignore"):
        razon = np.where(cand_frame >= 0, cand_score / np.maximum(cand_score[:, :1], 1e-20), -np.inf)
    razon = np.where(razon < RAZON_MIN, -np.inf, razon)          # nunca una foto que lo vea mucho peor
    razon[:, 0] = np.where(cand_frame[:, 0] >= 0, 1.0, -np.inf)
    rng_ = np.random.default_rng(0)
    for it_ in range(int(os.environ.get("LEVANTA_VUELTAS", "40"))):
        valor = razon.copy()
        for c in range(NCAND):
            for src, dst in ((a, b), (b, a)):
                hit = labels[src] == cand_frame[dst, c]
                valor[:, c] += LAMBDA_VECINOS * np.bincount(dst[hit], minlength=nF)
        nuevo = cand_frame[np.arange(nF), valor.argmax(1)]
        cambia = (nuevo != labels) & (labels >= 0) & (rng_.random(nF) < 0.6)
        labels[cambia] = nuevo[cambia]
        if cambia.sum() < nF * 2e-5:
            break

    # --- igualación de exposición/balance entre fotos
    gains = np.ones((K, 3))
    if harmonize:
        gains = _harmonize_gains(frames, C, labels, second_frame, K)

    # --- UV de cada triángulo en su foto
    used = np.unique(labels[labels >= 0])
    corner_uv = np.zeros((nF, 3, 2))
    for k in used:
        fr = frames[k]
        fx, fy, cx, cy = fr["fx"], fr["fy"], fr["cx"], fr["cy"]
        Tc = np.array(fr["T"], float).reshape(4, 4).T @ ARKIT_TO_CV
        R, t = Tc[:3, :3], Tc[:3, 3]
        sel = np.nonzero(labels == k)[0]
        Pv = (V[F[sel]].reshape(-1, 3) - t) @ R
        corner_uv[sel] = np.stack([fx * Pv[:, 0] / Pv[:, 2] + cx, fy * Pv[:, 1] / Pv[:, 2] + cy], 1).reshape(-1, 3, 2)

    # --- parches: grupos de triángulos vecinos que usan la misma foto. Solo se copia a la textura
    # el pedazo de foto que cada parche usa (no la foto entera): menos memoria y carga más rápida.
    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components
    a, b = adj[:, 0], adj[:, 1]
    same = (labels[a] == labels[b]) & (labels[a] >= 0)
    G = coo_matrix((np.ones(int(same.sum()), bool), (a[same], b[same])), shape=(nF, nF))
    _, comp = connected_components(G, directed=False)
    lab_faces = np.nonzero(labels >= 0)[0]
    _, chart_of = np.unique(comp[lab_faces], return_inverse=True)      # parche de cada cara con foto
    nC = int(chart_of.max()) + 1 if len(lab_faces) else 0
    PAD = 3
    cmin = np.full((nC, 2), np.inf)
    cmax = np.full((nC, 2), -np.inf)
    uvf = corner_uv[lab_faces]
    np.minimum.at(cmin, chart_of, uvf.min(1))
    np.maximum.at(cmax, chart_of, uvf.max(1))
    chart_label = np.zeros(nC, np.int32)
    chart_label[chart_of] = labels[lab_faces]
    wh = np.array([[int(frames[k]["w"]), int(frames[k]["h"])] for k in range(K)])
    lo = np.maximum(np.floor(cmin).astype(int) - PAD, 0)
    hi = np.minimum(np.ceil(cmax).astype(int) + PAD, wh[chart_label] - 1)
    # detalle máximo útil: con fotos de 12 MP un parche puede tener mucho más detalle del que se ve;
    # se limita a LEVANTA_MM_POR_PIXEL (0.2 mm por defecto) para que el modelo no se haga ingobernable
    mm_px = float(os.environ.get("LEVANTA_MM_POR_PIXEL", "0.2"))
    tsc = np.full(nC, float(texture_scale))
    if nC:
        A3 = np.linalg.norm(np.cross(V[F[lab_faces, 1]] - V[F[lab_faces, 0]],
                                     V[F[lab_faces, 2]] - V[F[lab_faces, 0]]), axis=1) / 2
        d1, d2 = uvf[:, 1] - uvf[:, 0], uvf[:, 2] - uvf[:, 0]
        Auv = np.abs(d1[:, 0] * d2[:, 1] - d1[:, 1] * d2[:, 0]) / 2
        sa = np.bincount(chart_of, weights=A3, minlength=nC)
        su = np.bincount(chart_of, weights=Auv, minlength=nC)
        with np.errstate(divide="ignore", invalid="ignore"):
            px_m = np.sqrt(su / sa)                                   # píxeles de foto por metro de superficie
        lim = 1000.0 / mm_px
        tsc = np.where(np.isfinite(px_m) & (px_m > lim), lim / px_m, tsc)
        tsc = np.minimum(tsc, float(texture_scale)).clip(0.05, 1.0)
    tsc, csize, place, n_pages = _acomodar(hi - lo + 1, tsc, page_size, max_paginas if nC else None)

    # --- nivelado de costuras: corrección suave de color para que no se noten las uniones entre fotos
    # (antes de reservar las páginas de textura: así no compiten por la memoria)
    nivel = None
    if harmonize and nC:
        _avance(0.64, "Igualando el color entre fotos")
        nivel = _nivelar_costuras(frames, F, labels, lab_faces, corner_uv, gains, K)

    # triángulos sin foto: cada uno recibe un cuadrito con su propio color (del LiDAR), no un gris único
    none = np.nonzero(labels < 0)[0]
    CELL = 4
    cols_pp = page_size // CELL
    per_page = cols_pp * cols_pp
    n_color_pages = int(math.ceil(len(none) / per_page)) if len(none) else 0
    pages = [np.full((page_size, page_size, 3), 128, np.uint8) for _ in range(n_pages + n_color_pages)]
    llenos = [np.zeros((page_size, page_size), bool) for _ in range(n_pages)]      # píxeles con foto
    page_of = np.zeros(nF, np.int32)
    face_uv = np.zeros((nF, 3, 2))

    f_ord =np.argsort(chart_of, kind="stable")
    f_ini = np.searchsorted(chart_of[f_ord], np.arange(nC + 1)) if nC else np.zeros(1, int)

    _avance(0.66, "Armando la textura con las fotos")
    order = np.argsort(chart_label, kind="stable")
    bounds = np.searchsorted(chart_label[order], np.arange(K + 1))
    from concurrent.futures import ThreadPoolExecutor as _TPE
    from collections import deque
    from paralelo import nucleos as _nucleos

    def _leer(k):
        return cv2.imread(frames[k]["jpg"], cv2.IMREAD_COLOR)

    # las fotos se decodifican en varios hilos por adelantado (con 12 MP es lo más lento); el pegado es en orden
    ventana = max(2, min(12, _nucleos()))
    with _TPE(max_workers=ventana) as ex_img:
        cola = deque()
        it = iter(enumerate(used))

        def _llenar():
            while len(cola) < ventana:
                try:
                    j_, k_ = next(it)
                except StopIteration:
                    return
                cola.append((j_, k_, ex_img.submit(_leer, k_)))
        _llenar()
        while cola:
            j, k, fut = cola.popleft()
            _llenar()
            if j % 10 == 0:
                _avance(0.66 + 0.09 * j / max(1, len(used)), f"Armando la textura con las fotos ({j + 1} de {len(used)})")
            img = fut.result()
            if img is None:
                continue
            g_bgr = gains[k][::-1].astype(np.float32) if harmonize else None
            for c in order[bounds[k]:bounds[k + 1]]:
                crop = img[lo[c, 1]:hi[c, 1] + 1, lo[c, 0]:hi[c, 0] + 1]
                if g_bgr is not None:          # la ganancia se aplica solo al pedazo usado, no a toda la foto
                    crop = np.clip(crop.astype(np.float32) * g_bgr, 0, 255).astype(np.uint8)
                if nivel is not None:
                    crop = _aplicar_nivel(crop, nivel, f_ord[f_ini[c]:f_ini[c + 1]], uvf, lo[c])
                if tsc[c] != 1.0:
                    crop = cv2.resize(crop, (int(csize[c, 0]), int(csize[c, 1])), interpolation=cv2.INTER_AREA)
                pg, px, py = place[c]
                pages[pg][py:py + crop.shape[0], px:px + crop.shape[1]] = crop
                llenos[pg][py:py + crop.shape[0], px:px + crop.shape[1]] = True
            del img
    if nC:
        lo_f, pl_f = lo[chart_of], place[chart_of]
        cu = (uvf[..., 0] - lo_f[:, None, 0] + 0.5) * tsc[chart_of][:, None] + pl_f[:, None, 1]
        cv_ = (uvf[..., 1] - lo_f[:, None, 1] + 0.5) * tsc[chart_of][:, None] + pl_f[:, None, 2]
        face_uv[lab_faces] = np.stack([cu / page_size, 1.0 - cv_ / page_size], -1)
        page_of[lab_faces] = pl_f[:, 0]
    if len(none):
        col = (np.clip(VC[F[none]].mean(1), 0, 1) * 255).astype(np.uint8)[:, ::-1]      # BGR
        n = np.arange(len(none))
        pg = n_pages + n // per_page
        gx = (n % per_page) % cols_pp
        gy = (n % per_page) // cols_pp
        for q in range(n_color_pages):
            m = pg == n_pages + q
            cell = np.full((cols_pp, cols_pp, 3), 128, np.uint8)
            cell[gy[m], gx[m]] = col[m]
            pages[n_pages + q][:] = np.repeat(np.repeat(cell, CELL, 0), CELL, 1)
        cuv = np.stack([(gx * CELL + CELL / 2) / page_size, 1.0 - (gy * CELL + CELL / 2) / page_size], -1)
        face_uv[none] = cuv[:, None, :]
        page_of[none] = pg
    # los huecos entre parches toman el color de la orilla del parche vecino (no gris): al alejarse,
    # Navisworks mezcla píxeles vecinos y el gris/negro se veía como costuras y manchas
    for q in range(n_pages):
        pages[q] = _rellenar_huecos(pages[q], llenos[q])
    del llenos
    n_photo_pages = n_pages
    n_pages = len(pages)
    # recortar la última página de color a lo usado no hace falta: JPEG la comprime casi a nada

    os.makedirs(out_dir, exist_ok=True)
    _avance(0.75, "Guardando el modelo con fotos")
    _export(V * scale, F, face_uv, page_of, pages, out_dir, to_z_up, origen_mm)
    # si el modelo se creó de nuevo con menos páginas, se quitan las imágenes sobrantes del modelo anterior
    try:
        k = len(pages)
        while os.path.exists(os.path.join(out_dir, "obj", f"textura_{k}.jpg")):
            os.remove(os.path.join(out_dir, "obj", f"textura_{k}.jpg"))
            k += 1
    except OSError:
        pass
    if comparar:
        try:
            comparar_con_fotos(V, F, face_uv, page_of, pages, comparar[1], comparar[0])
        except Exception as e:      # noqa: BLE001 — es solo una comprobación
            _log(f"  (comparación con las fotos omitida: {e})")
    _log(f"  {len(used)} fotos usadas en {nC:,} parches, {n_photo_pages} página(s) de fotos + "
         f"{n_color_pages} de color, {page_size}², {time.time() - t0:.0f} s")
    return {"triangles": nF, "photos_used": int(len(used)), "pages": n_pages,
            "coverage": float((labels >= 0).mean())}


def comparar_con_fotos(V, F, face_uv, page_of, pages, fotos, out_dir, n=8, ancho=1280):
    """Comprobación con fotos reales: se "toma" una foto del modelo terminado desde la posición de n fotos del
    escaneo (de preferencia, fotos que NO se usaron para pintarlo) y se compara con la foto real.
    Guarda comp_XX.jpg (modelo | foto real) y comparacion.json con el parecido de cada una."""
    import json
    if not fotos:
        return None
    os.makedirs(out_dir, exist_ok=True)
    sc = o3d.t.geometry.RaycastingScene()
    sc.add_triangles(o3d.core.Tensor(V.astype(np.float32)), o3d.core.Tensor(F.astype(np.uint32)))
    sel = [fotos[i] for i in np.unique(np.linspace(0, len(fotos) - 1, min(n, len(fotos))).round().astype(int))]
    filas = []
    for q, fr in enumerate(sel):
        foto = cv2.imread(fr["jpg"], cv2.IMREAD_COLOR)
        if foto is None:
            continue
        s_ = ancho / float(fr["w"])
        w, h = ancho, int(round(float(fr["h"]) * s_))
        foto = cv2.resize(foto, (w, h), interpolation=cv2.INTER_AREA)
        fx, fy = fr["fx"] * s_, fr["fy"] * s_
        cx, cy = (fr["cx"] + 0.5) * s_ - 0.5, (fr["cy"] + 0.5) * s_ - 0.5
        Tc = np.array(fr["T"], float).reshape(4, 4).T @ ARKIT_TO_CV
        uu, vv = np.meshgrid(np.arange(w), np.arange(h))
        d = np.stack([(uu - cx) / fx, (vv - cy) / fy, np.ones_like(uu, float)], -1).reshape(-1, 3) @ Tc[:3, :3].T
        rays = np.concatenate([np.broadcast_to(Tc[:3, 3], d.shape), d], 1).astype(np.float32)
        hit = sc.cast_rays(o3d.core.Tensor(rays))
        ids = hit["primitive_ids"].numpy()
        ok = ids != sc.INVALID_ID
        if ok.mean() < 0.05:
            continue
        b = hit["primitive_uvs"].numpy()[ok]
        fu = face_uv[ids[ok]]
        uv = fu[:, 0] * (1 - b[:, :1] - b[:, 1:]) + fu[:, 1] * b[:, :1] + fu[:, 2] * b[:, 1:]
        ren = np.zeros((h * w, 3), np.float32)
        idx, pg = np.nonzero(ok)[0], page_of[ids[ok]]
        for k in np.unique(pg):
            m = pg == k
            T = pages[k]
            H, W = T.shape[:2]
            mx = np.clip(uv[m, 0] * W - 0.5, 0, W - 1.001)
            my = np.clip((1 - uv[m, 1]) * H - 0.5, 0, H - 1.001)
            x0, y0 = mx.astype(int), my.astype(int)
            ax, ay = (mx - x0)[:, None], (my - y0)[:, None]
            ren[idx[m]] = (T[y0, x0] * (1 - ax) + T[y0, x0 + 1] * ax) * (1 - ay) \
                + (T[y0 + 1, x0] * (1 - ax) + T[y0 + 1, x0 + 1] * ax) * ay
        ren = ren.reshape(h, w, 3)
        m2 = cv2.erode(ok.reshape(h, w).astype(np.uint8), np.ones((5, 5), np.uint8)) > 0
        if m2.sum() < 1000:
            continue
        a, f_ = ren[m2], foto.astype(np.float32)[m2]
        gan = (a * f_).sum(0) / np.maximum((a * a).sum(0), 1e-6)        # misma exposición antes de comparar
        dif = np.abs(a * gan - f_)
        lap = lambda im: np.abs(cv2.Laplacian(cv2.cvtColor(np.clip(im, 0, 255).astype(np.uint8), cv2.COLOR_BGR2GRAY),
                                              cv2.CV_32F))[m2].mean()
        filas.append({"foto": os.path.basename(fr["jpg"]), "ancho_foto": int(fr["w"]),
                      "error_color": round(float(dif.mean()), 2),
                      "psnr_db": round(float(10 * np.log10(255.0 ** 2 / max(float((dif ** 2).mean()), 1e-6))), 2),
                      "nitidez": round(float(lap(ren) / max(lap(foto), 1e-6)), 3),
                      "cubierto": round(float(ok.mean()), 3)})
        cv2.imwrite(os.path.join(out_dir, f"comp_{q:02d}.jpg"),
                    np.hstack([np.clip(ren, 0, 255).astype(np.uint8), foto]), [cv2.IMWRITE_JPEG_QUALITY, 88])
    if not filas:
        return None
    res = {"error_color": round(float(np.mean([f["error_color"] for f in filas])), 2),
           "psnr_db": round(float(np.mean([f["psnr_db"] for f in filas])), 2),
           "nitidez": round(float(np.mean([f["nitidez"] for f in filas])), 3),
           "cubierto": round(float(np.mean([f["cubierto"] for f in filas])), 3), "fotos": filas,
           "nota": "modelo visto desde la posición de fotos reales; error_color sobre 255 (menos es mejor), "
                   "nitidez 1.0 = igual de nítido que la foto, cubierto = parte de la foto que el modelo llena"}
    with open(os.path.join(out_dir, "comparacion.json"), "w", encoding="utf-8") as f:
        json.dump(res, f, ensure_ascii=False, indent=1)
    _log(f"  comparación con {len(filas)} fotos reales: error de color {res['error_color']:.1f}/255, "
         f"nitidez {res['nitidez']:.2f}, cubre {res['cubierto'] * 100:.0f} %")
    return res


def _rellenar_huecos(img, mask):
    """Rellena los píxeles sin foto con los colores de alrededor (empuje y jalón por pirámide)."""
    if mask.all() or not mask.any():
        return img
    niveles = []
    c = img.astype(np.float32) * mask[..., None]
    w = mask.astype(np.float32)
    while min(c.shape[:2]) > 8:
        niveles.append((c, w))
        c = cv2.resize(c, (c.shape[1] // 2, c.shape[0] // 2), interpolation=cv2.INTER_AREA)
        w = cv2.resize(w, (w.shape[1] // 2, w.shape[0] // 2), interpolation=cv2.INTER_AREA)
    rell = c / np.maximum(w, 1e-6)[..., None]
    for c, w in reversed(niveles):
        up = cv2.resize(rell, (c.shape[1], c.shape[0]), interpolation=cv2.INTER_LINEAR)
        rell = np.where(w[..., None] > 1e-6, c / np.maximum(w, 1e-6)[..., None], up)
    out = img.copy()
    out[~mask] = np.clip(rell[~mask], 0, 255).astype(np.uint8)
    return out


def _img_chica(fr):
    """Foto para medir colores: las de 12 MP se leen a media resolución (mucho más rápido). Devuelve (img, factor)."""
    if int(fr["w"]) > 3000:
        return cv2.imread(fr["jpg"], cv2.IMREAD_REDUCED_COLOR_2), 0.5
    return cv2.imread(fr["jpg"], cv2.IMREAD_COLOR), 1.0


def _project(fr, P):
    Tc = np.array(fr["T"], float).reshape(4, 4).T @ ARKIT_TO_CV
    Pc = (P - Tc[:3, 3]) @ Tc[:3, :3]
    z = np.maximum(Pc[:, 2], 1e-6)
    return fr["fx"] * Pc[:, 0] / z + fr["cx"], fr["fy"] * Pc[:, 1] / z + fr["cy"]


def _nivelar_costuras(frames, F, labels, lab_faces, corner_uv, gains, K, lam=0.15, max_dif=70.0):
    """
    Nivelado global de costuras (como en el software de fotogrametría): para cada vértice y la foto que
    lo pinta se calcula una corrección de color (suma, por canal) tal que
      · en los vértices donde se juntan dos fotos, los dos colores corregidos coincidan, y
      · dentro de una misma foto la corrección cambie poco a poco (no se nota).
    Devuelve (corrección por esquina de cada cara con foto [n,3,3] en BGR).
    """
    from scipy.sparse import coo_matrix
    from scipy.sparse.linalg import lsqr
    Fl = F[lab_faces]                                   # [n,3]
    kk = np.repeat(labels[lab_faces], 3)
    vv = Fl.reshape(-1)
    key = vv.astype(np.int64) * K + kk
    uniq, first, inv = np.unique(key, return_index=True, return_inverse=True)
    nP = len(uniq)
    pv, pk = uniq // K, (uniq % K).astype(np.int64)
    puv = corner_uv[lab_faces].reshape(-1, 2)[first]
    # color de cada (vértice, foto)
    col = np.zeros((nP, 3), np.float32)
    orden = np.argsort(pk, kind="stable")
    lim = np.searchsorted(pk[orden], np.arange(K + 1))
    for k in range(K):
        sel = orden[lim[k]:lim[k + 1]]
        if len(sel) == 0:
            continue
        img, fz = _img_chica(frames[k])
        if img is None:
            continue
        img = cv2.blur(img, (5, 5)).astype(np.float32) * gains[k][::-1].astype(np.float32)
        h, w = img.shape[:2]
        x = np.clip(np.round(puv[sel, 0] * fz).astype(int), 0, w - 1)
        y = np.clip(np.round(puv[sel, 1] * fz).astype(int), 0, h - 1)
        col[sel] = img[y, x]
    # costuras: pares consecutivos del mismo vértice (uniq está ordenado por vértice)
    mismo = np.nonzero(pv[1:] == pv[:-1])[0]
    a, b = mismo, mismo + 1
    dif = col[b] - col[a]
    ok = (np.abs(dif).max(1) < max_dif) & (col[a].min(1) > 8) & (col[b].min(1) > 8) \
        & (col[a].max(1) < 250) & (col[b].max(1) < 250)       # diferencias enormes = otra cosa, no exposición
    a, b, dif = a[ok], b[ok], dif[ok]
    if len(a) < 100:
        return None
    # suavidad dentro de la misma foto: aristas de cada cara.
    # Ahorro de memoria (en una PC de 5 GB esta matriz llegaba a pedir más de 5 GB y la PC paginaba al disco
    # durante más de una hora): cada arista interior sale en sus dos caras; se guarda UNA vez con peso
    # lam*sqrt(veces), que da exactamente las mismas ecuaciones normales (mismo resultado), y la matriz usa
    # índices de 32 bits y valores float32.
    pc = inv.reshape(-1, 3).astype(np.int64)
    ea =np.r_[pc[:, 0], pc[:, 1], pc[:, 2]]
    eb = np.r_[pc[:, 1], pc[:, 2], pc[:, 0]]
    lo_e, hi_e = np.minimum(ea, eb), np.maximum(ea, eb)
    del ea, eb
    claves, veces = np.unique(lo_e * nP + hi_e, return_counts=True)
    del lo_e, hi_e
    ea = (claves // nP).astype(np.int32)
    eb = (claves % nP).astype(np.int32)
    del claves
    pesos = (lam * np.sqrt(veces)).astype(np.float32)
    del veces
    nS, nE = len(a), len(ea)
    mu = 0.01
    i32 = lambda x: np.asarray(x, dtype=np.int32)        # noqa: E731
    rows = np.concatenate([i32(np.arange(nS)), i32(np.arange(nS)), i32(nS + np.arange(nE)), i32(nS + np.arange(nE)),
                           i32(nS + nE + np.arange(nP))])
    cols = np.concatenate([i32(a), i32(b), ea, eb, i32(np.arange(nP))])
    vals = np.concatenate([np.ones(nS, np.float32), -np.ones(nS, np.float32), pesos, -pesos,
                           np.full(nP, mu, np.float32)])
    del ea, eb, pesos
    A = coo_matrix((vals, (rows, cols)), shape=(nS + nE + nP, nP)).tocsr()
    del rows, cols, vals                                 # la copia COO ya no hace falta
    g = np.zeros((nP, 3), np.float32)
    for ch in range(3):
        rhs = np.zeros(nS + nE + nP, np.float64)
        rhs[:nS] = dif[:, ch]
        g[:, ch] = lsqr(A, rhs, atol=1e-4, btol=1e-4, iter_lim=250)[0]
        del rhs
    del A
    g = np.clip(g, -60, 60)
    antes = np.abs(dif).mean()
    despues = np.abs(dif - (g[a] - g[b])).mean()
    _log(f"  nivelado de costuras: {nS:,} uniones; diferencia media de color {antes:.1f} -> {despues:.1f} (de 255)")
    return g[inv].reshape(-1, 3, 3)


def _aplicar_nivel(crop, nivel, caras, uvf, lo_c):
    """Suma al recorte de foto de un parche su corrección de color (interpolada por triángulo y suavizada)."""
    off = nivel[caras]                                 # [m,3 esquinas,3 canales]
    medio = off.reshape(-1, 3).mean(0)
    if np.abs(off).max() < 1.5:
        return crop
    h, w = crop.shape[:2]
    if h * w < 80 or len(caras) < 3:
        campo = np.broadcast_to(medio, (h, w, 3))
    else:
        campo = np.empty((h, w, 3), np.float32)
        campo[:] = medio
        tri = np.round(uvf[caras] - lo_c).astype(np.int32)      # [m,3,2] en píxeles del recorte
        tm = off.mean(1)
        for t, c in zip(tri, tm):
            cv2.fillConvexPoly(campo, t, (float(c[0]), float(c[1]), float(c[2])))
        campo = cv2.blur(campo, (7, 7))
    return np.clip(crop.astype(np.float32) + campo, 0, 255).astype(np.uint8)


def _harmonize_gains(frames, C, labels, second, K, max_pairs=400_000):
    """Ganancia RGB por foto para que una misma superficie tenga el mismo color en todas.
    Usa pares (mejor foto, segunda mejor) del mismo triángulo y resuelve mínimos cuadrados en log."""
    from scipy.sparse import coo_matrix
    from scipy.sparse.linalg import lsqr

    pairs = np.nonzero((labels >= 0) & (second >= 0) & (second != labels))[0]
    if len(pairs) < 1000:
        return np.ones((K, 3))
    rng = np.random.default_rng(0)
    if len(pairs) > max_pairs:
        pairs = rng.choice(pairs, max_pairs, replace=False)
    colA = np.zeros((len(pairs), 3))
    colB = np.zeros((len(pairs), 3))
    la, lb = labels[pairs], second[pairs]
    for k in range(K):
        ia = np.nonzero(la == k)[0]
        ib = np.nonzero(lb == k)[0]
        if len(ia) == 0 and len(ib) == 0:
            continue
        img, fz = _img_chica(frames[k])
        if img is None:
            continue
        img = cv2.blur(img, (9, 9)).astype(np.float64)[..., ::-1]
        h, w = img.shape[:2]
        for sel, out in ((ia, colA), (ib, colB)):
            if len(sel) == 0:
                continue
            u, v = _project(frames[k], C[pairs[sel]])
            u = np.clip(np.round(u * fz).astype(int), 0, w - 1)
            v = np.clip(np.round(v * fz).astype(int), 0, h - 1)
            out[sel] = img[v, u]
    ok = ((colA > 12) & (colA < 245) & (colB > 12) & (colB < 245)).all(1)
    la, lb, colA, colB = la[ok], lb[ok], colA[ok], colB[ok]
    n = len(la)
    if n < 1000:
        return np.ones((K, 3))
    lam = 0.05 * math.sqrt(n / K)
    rows = np.r_[np.arange(n), np.arange(n), n + np.arange(K)]
    cols = np.r_[la, lb, np.arange(K)]
    vals = np.r_[np.ones(n), -np.ones(n), np.full(K, lam)]
    A = coo_matrix((vals, (rows, cols)), shape=(n + K, K)).tocsr()
    gains = np.ones((K, 3))
    for ch in range(3):
        b = np.r_[np.log(colB[:, ch]) - np.log(colA[:, ch]), np.zeros(K)]
        g = lsqr(A, b, atol=1e-8, btol=1e-8, iter_lim=2000)[0]
        gains[:, ch] = np.exp(np.clip(g, -0.5, 0.5))
    _log(f"  igualación de color: {n:,} pares, ganancia p5–p95 "
         f"{np.percentile(gains, 5):.2f}–{np.percentile(gains, 95):.2f}")
    return gains


# El OBJ no se entrega (Navisworks usa el FBX); se puede pedir con --obj en procesar_rgbd.
EXPORTAR_OBJ = False
# El GLB era para "Revisar 3D" en la PC; ya no se entrega (solo FBX para Navisworks y un USDZ ligero para el iPhone)
HACER_GLB = os.environ.get("LEVANTA_GLB", "0") == "1"
HACER_USDZ = os.environ.get("LEVANTA_USDZ", "0") == "1"      # "Revisar 3D" del iPhone ya solo usa la nube en vivo


def _export(V, F, face_uv, page_of, pages, out_dir, to_z_up, origen_mm=None):
    import trimesh
    from PIL import Image

    # GLB (Y arriba, como glTF): una malla por página
    scene = trimesh.Scene()
    obj_dir = os.path.join(out_dir, "obj")
    os.makedirs(obj_dir, exist_ok=True)
    Vz = V if to_z_up is None else (np.c_[V, np.ones(len(V))] @ to_z_up.T)[:, :3]
    obj_lines = ["mtllib modelo_texturizado.mtl"]
    mtl_lines = []
    usd_parts = []
    cad_parts = []          # para FBX (Navisworks) y 3MF (SolidWorks): mm, Z arriba
    v_off = 0
    for pg, img in enumerate(pages):
        sel = np.nonzero(page_of == pg)[0]
        if len(sel) == 0:
            continue
        # vértices únicos por (vértice original, uv)
        corners = F[sel].reshape(-1)
        uvs = face_uv[sel].reshape(-1, 2)
        key = np.c_[corners, np.round(uvs * 1e6).astype(np.int64)]
        uk, inv = np.unique(key, axis=0, return_inverse=True)
        inv = inv.reshape(-1)
        verts = V[uk[:, 0].astype(int)]
        uv_unique = np.zeros((len(uk), 2))
        uv_unique[inv] = uvs
        faces = inv.reshape(-1, 3)
        if HACER_GLB:
            ok_, enc = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, 92])
            rgb = Image.open(io.BytesIO(enc.tobytes()))          # conserva formato JPEG dentro del GLB
            rgb.load()
            mat = trimesh.visual.material.PBRMaterial(baseColorTexture=rgb, metallicFactor=0.0, roughnessFactor=1.0,
                                                      doubleSided=True)
            tm = trimesh.Trimesh(vertices=verts, faces=faces,
                                 visual=trimesh.visual.TextureVisuals(uv=uv_unique, material=mat), process=False)
            scene.add_geometry(tm, geom_name=f"pagina_{pg}")
        usd_parts.append((pg, verts, faces, uv_unique))

        # OBJ (Z arriba, milímetros): Navisworks lo abre con sus fotos
        tex_name = f"textura_{pg}.jpg"
        cv2.imwrite(os.path.join(obj_dir, tex_name), img, [cv2.IMWRITE_JPEG_QUALITY, 95])
        mtl_lines += [f"newmtl pagina_{pg}", "Ka 1 1 1", "Kd 1 1 1", "Ks 0 0 0", "d 1", "illum 1",
                      f"map_Kd {tex_name}", ""]
        vz = Vz[uk[:, 0].astype(int)]
        good = (faces[:, 0] != faces[:, 1]) & (faces[:, 1] != faces[:, 2]) & (faces[:, 0] != faces[:, 2])
        cad_parts.append((pg, vz * 1000.0 - (0 if origen_mm is None else origen_mm), faces[good], uv_unique, tex_name))
        if EXPORTAR_OBJ:
            obj_lines.append(f"o pagina_{pg}")
            obj_lines += [f"v {p[0]:.2f} {p[1]:.2f} {p[2]:.2f}" for p in vz * 1000.0]   # milímetros, como el STL
            obj_lines += [f"vt {q[0]:.6f} {q[1]:.6f}" for q in uv_unique]
            obj_lines.append(f"usemtl pagina_{pg}")
            ff = faces + 1 + v_off
            obj_lines += [f"f {a}/{a} {b}/{b} {c}/{c}" for a, b, c in ff]
        v_off += len(verts)

    # GLB y USDZ: no se entregan como archivos, pero son los que usa "Revisar 3D y medir" (PC e iPhone)
    t1 = time.time()
    if HACER_GLB:
        scene.export(os.path.join(out_dir, "modelo_texturizado.glb"))
    t2 = time.time()
    try:
        if HACER_USDZ:
            _export_usdz(usd_parts, obj_dir, os.path.join(out_dir, "modelo_texturizado.usdz"))
    except ImportError:
        _log("  (sin usd-core: no se generó USDZ)")
    t3 = time.time()
    if EXPORTAR_OBJ:
        with open(os.path.join(obj_dir, "modelo_texturizado.obj"), "w") as f:
            f.write("\n".join(obj_lines) + "\n")
        with open(os.path.join(obj_dir, "modelo_texturizado.mtl"), "w") as f:
            f.write("\n".join(mtl_lines) + "\n")
    del obj_lines
    t4 = time.time()
    # Navisworks (FBX con texturas); el 3MF de SolidWorks ya no se usa
    from formatos_cad import write_fbx
    _avance(0.9, "Guardando el modelo con fotos para Navisworks (FBX)")
    write_fbx(os.path.join(obj_dir, "modelo_navisworks.fbx"), cad_parts, centrar=origen_mm is None)
    t5 = time.time()
    _log(f"  guardado: GLB {t2 - t1:.0f} s · USDZ {t3 - t2:.0f} s · OBJ {t4 - t3:.0f} s · FBX+3MF {t5 - t4:.0f} s")


def _export_usdz(parts, tex_dir, usdz_path):
    """USDZ para abrir directo en el iPhone (Vista rápida / AR). Metros, Y arriba."""
    from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdUtils, Vt

    # Para el iPhone: las páginas de 4096² pesan ~64 MB cada una ya abiertas en memoria y con decenas de páginas
    # cierran la app. Se reducen a ~50 millones de píxeles en total (el FBX de Navisworks conserva todo el detalle).
    import shutil
    import cv2
    n_pag = max(1, len(parts))
    lado = 512
    while lado < 2048 and (lado * 2) ** 2 * n_pag <= 50e6:
        lado *= 2
    ligero = os.path.join(tex_dir, "_usdz_ligero")
    os.makedirs(ligero, exist_ok=True)
    for pg, _v, _f, _uv in parts:
        im = cv2.imread(os.path.join(tex_dir, f"textura_{pg}.jpg"), cv2.IMREAD_COLOR)
        if im is None:
            continue
        if im.shape[1] > lado:
            im = cv2.resize(im, (lado, lado), interpolation=cv2.INTER_AREA)
        cv2.imwrite(os.path.join(ligero, f"textura_{pg}.jpg"), im, [cv2.IMWRITE_JPEG_QUALITY, 88])
    usdc = os.path.join(ligero, "modelo_texturizado.usdc")
    stage = Usd.Stage.CreateNew(usdc)
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.y)
    UsdGeom.SetStageMetersPerUnit(stage, 1.0)
    root = UsdGeom.Xform.Define(stage, "/Modelo")
    stage.SetDefaultPrim(root.GetPrim())
    for pg, verts, faces, uv in parts:
        mesh = UsdGeom.Mesh.Define(stage, f"/Modelo/pagina_{pg}")
        mesh.CreatePointsAttr(Vt.Vec3fArray.FromNumpy(np.ascontiguousarray(verts, dtype=np.float32)))
        mesh.CreateFaceVertexCountsAttr(Vt.IntArray.FromNumpy(np.full(len(faces), 3, np.int32)))
        mesh.CreateFaceVertexIndicesAttr(Vt.IntArray.FromNumpy(np.ascontiguousarray(faces.reshape(-1), dtype=np.int32)))
        mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
        mesh.CreateDoubleSidedAttr(True)
        lo, hi = verts.min(0), verts.max(0)
        mesh.CreateExtentAttr(Vt.Vec3fArray([Gf.Vec3f(*lo.tolist()), Gf.Vec3f(*hi.tolist())]))
        st = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar("st", Sdf.ValueTypeNames.TexCoord2fArray,
                                                     UsdGeom.Tokens.vertex)
        st.Set(Vt.Vec2fArray.FromNumpy(np.ascontiguousarray(uv, dtype=np.float32)))

        mpath = f"/Modelo/Materiales/pagina_{pg}"
        mat = UsdShade.Material.Define(stage, mpath)
        pbr = UsdShade.Shader.Define(stage, mpath + "/PBR")
        pbr.CreateIdAttr("UsdPreviewSurface")
        pbr.CreateInput("roughness", Sdf.ValueTypeNames.Float).Set(1.0)
        pbr.CreateInput("metallic", Sdf.ValueTypeNames.Float).Set(0.0)
        reader = UsdShade.Shader.Define(stage, mpath + "/stReader")
        reader.CreateIdAttr("UsdPrimvarReader_float2")
        reader.CreateInput("varname", Sdf.ValueTypeNames.String).Set("st")
        reader.CreateOutput("result", Sdf.ValueTypeNames.Float2)
        tex = UsdShade.Shader.Define(stage, mpath + "/Textura")
        tex.CreateIdAttr("UsdUVTexture")
        tex.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(f"textura_{pg}.jpg")
        tex.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(reader.ConnectableAPI(), "result")
        tex.CreateInput("sourceColorSpace", Sdf.ValueTypeNames.Token).Set("sRGB")
        tex.CreateOutput("rgb", Sdf.ValueTypeNames.Float3)
        pbr.CreateInput("diffuseColor", Sdf.ValueTypeNames.Color3f).ConnectToSource(tex.ConnectableAPI(), "rgb")
        mat.CreateSurfaceOutput().ConnectToSource(pbr.ConnectableAPI(), "surface")
        UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(mat)
    stage.GetRootLayer().Save()
    del stage
    if os.path.exists(usdz_path):
        os.remove(usdz_path)
    UsdUtils.CreateNewARKitUsdzPackage(usdc, usdz_path)
    shutil.rmtree(ligero, ignore_errors=True)
