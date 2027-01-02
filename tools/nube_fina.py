#!/usr/bin/env python3
"""Detalle fino de la nube dentro de las cajas de «Encuadrar objeto» (y de la pieza en la mano).

La nube general toma las lecturas tal cual, un punto cada 6 mm, y su color de la foto reducida al tamaño de la
profundidad (256×192). Dentro de cada caja se hace distinto:

  1. se juntan las tomas que ven la caja y se corrige la pequeña deriva entre ellas (ICP);
  2. sus lecturas se funden en una sola superficie, que promedia el ruido del sensor;
  3. sobre esa superficie se reparten puntos parejos, cada 0.5 mm;
  4. cada punto toma su color de la foto que lo ve más de cerca y de frente, a resolución completa.

La forma fina la sigue limitando el sensor: lo que se gana es limpieza, densidad y color nítido.
"""
import math
import os

import cv2
import numpy as np
import open3d as o3d

import procesar_rgbd as P

CERCA = 1.5                 # m: hasta dónde cuenta una toma para una caja
PASO = 0.0005               # m: separación de los puntos; se lee hasta un rótulo chico
MAX_PUNTOS = 800_000        # por caja; una caja muy grande usa los puntos más separados
MAX_FOTOS = 100             # para colorear
MAX_TOMAS = 360             # para la forma; más ya no quita ruido y solo tarda
PESO_MIN = 2.0              # lecturas mínimas por celda para que haya superficie
MAX_TAN = 4.0               # pendiente máxima vista: con 2.5 (la general) la base de la pieza queda hueca

reg = o3d.pipelines.registration
o3c = o3d.core


def _camara(fr):
    T = P.pose_matrix(fr)
    return T[:3, :3], T[:3, 3]


def _tamano(fr):
    """(ancho, alto) de la foto de la toma: es a lo que se refieren fx, fy, cx, cy."""
    if "w" in fr and "h" in fr:
        return int(fr["w"]), int(fr["h"])
    alto, ancho = cv2.imread(fr["jpg"], cv2.IMREAD_COLOR).shape[:2]
    return ancho, alto


def _proyectar(puntos, fr):
    """Píxel (u, v) y profundidad z de puntos del mundo (metros) en la foto de esa toma."""
    R, t = _camara(fr)
    pc = (puntos - t) @ R
    z = -pc[:, 2]
    zz = np.where(np.abs(z) < 1e-6, 1e-6, z)
    return fr["fx"] * pc[:, 0] / zz + fr["cx"], -fr["fy"] * pc[:, 1] / zz + fr["cy"], z


def _cercanas(frames, c, h):
    """Tomas desde las que se ve la caja a menos de CERCA metros."""
    muestra = np.vstack([c, c + h * np.array([[x, y, z] for x in (-1, 1) for y in (-1, 1) for z in (-1, 1)])])
    out = []
    for fr in frames:
        _R, t = _camara(fr)
        if np.linalg.norm(np.maximum(np.abs(t - c) - h, 0)) > CERCA:
            continue
        w, alto = _tamano(fr)
        u, v, z = _proyectar(muestra, fr)
        if ((z > 0.05) & (u > -0.1 * w) & (u < 1.1 * w) & (v > -0.1 * alto) & (v < 1.1 * alto)).any():
            out.append(fr)
    return out


def _lecturas(fr, dw, dh, c, h):
    """Lecturas de la toma que caen dentro de la caja: (imagen de profundidad en mm, K, puntos del mundo)."""
    d = np.fromfile(fr["depth"], dtype="<u2")
    if d.size != dw * dh:
        return None
    d = d.reshape(dh, dw).copy()
    if os.path.exists(fr["conf"]):
        conf = np.fromfile(fr["conf"], dtype=np.uint8)
        if conf.size == dw * dh:
            d[conf.reshape(dh, dw) < 2] = 0
    ancho, alto = _tamano(fr)
    sx, sy = dw / ancho, dh / alto
    fx, fy = fr["fx"] * sx, fr["fy"] * sy
    cx, cy = (fr["cx"] + 0.5) * sx - 0.5, (fr["cy"] + 0.5) * sy - 0.5
    d = P.quitar_rasantes(d, fx, MAX_TAN)                    # fuera los puntos «voladores» de las orillas
    v, u = np.nonzero((d > 100) & (d < CERCA * 1000))
    z = d[v, u] * 0.001
    R, t = _camara(fr)
    pw = np.stack([(u - cx) / fx * z, -(v - cy) / fy * z, -z], 1) @ R.T + t
    dentro = (np.abs(pw - c) <= h + 0.02).all(1)
    recorte = np.zeros_like(d)
    recorte[v[dentro], u[dentro]] = d[v[dentro], u[dentro]]
    return recorte, (fx, fy, cx, cy), pw[dentro]


def _mover(puntos, T):
    return puntos @ T[:3, :3].T + T[:3, 3]


def _alinear(puntos, centro, vueltas=2):
    """Corrección (4×4) de cada toma para que sus lecturas coincidan entre sí (la deriva de ARKit)."""
    T = [np.eye(4) for _ in puntos]
    for _ in range(vueltas):
        todo = np.concatenate([_mover(p, T[k]) for k, p in enumerate(puntos)])
        ref = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(todo)).voxel_down_sample(0.003)
        if len(ref.points) < 500:
            break
        ref.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=0.012, max_nn=30))
        for k, p in enumerate(puntos):
            if len(p) < 300:
                continue
            src = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(p)).voxel_down_sample(0.003)
            r = reg.registration_icp(src, ref, 0.012, T[k],
                                     reg.TransformationEstimationPointToPlane(reg.TukeyLoss(k=0.006)),
                                     reg.ICPConvergenceCriteria(max_iteration=20))
            nueva = np.asarray(r.transformation)
            giro = np.degrees(np.arccos(np.clip((np.trace(nueva[:3, :3]) - 1) / 2, -1, 1)))
            # solo correcciones chicas: una grande es que el ICP se fue por otro lado
            if r.fitness > 0.5 and giro < 2.0 and np.linalg.norm(_mover(centro[None], nueva)[0] - centro) < 0.02:
                T[k] = nueva
    return T


def _superficie(tomas, voxel, c, h):
    """Funde las lecturas (ya alineadas) en una superficie. tomas: [(fr, profundidad mm, K, pose 4×4)]."""
    vbg = o3d.t.geometry.VoxelBlockGrid(("tsdf", "weight", "color"), (o3c.float32, o3c.float32, o3c.float32),
                                        ((1), (1), (3)), voxel_size=voxel, block_resolution=8,
                                        block_count=20000, device=o3c.Device("CPU:0"))
    alcance = CERCA + 0.5
    for fr, d, (fx, fy, cx, cy), pose in tomas:
        if not d.any():
            continue
        dh, dw = d.shape
        color = cv2.cvtColor(cv2.resize(cv2.imread(fr["jpg"], cv2.IMREAD_COLOR), (dw, dh),
                                        interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2RGB)
        Kt = o3c.Tensor(np.array([[fx, 0, cx + P.PIXEL_OFFSET], [0, fy, cy + P.PIXEL_OFFSET], [0, 0, 1.0]]))
        Et = o3c.Tensor(np.linalg.inv(pose @ P.ARKIT_TO_CV))
        dimg = o3d.t.geometry.Image(o3c.Tensor(np.ascontiguousarray(d)))
        cimg = o3d.t.geometry.Image(o3c.Tensor(np.ascontiguousarray(color)))
        bloques = vbg.compute_unique_block_coordinates(dimg, Kt, Et, 1000.0, alcance, trunc_voxel_multiplier=5.0)
        vbg.integrate(bloques, dimg, cimg, Kt, Et, 1000.0, alcance, trunc_voxel_multiplier=5.0)
    malla = vbg.extract_triangle_mesh(weight_threshold=PESO_MIN).to_legacy()
    if not len(malla.triangles):
        return None
    V, F = np.asarray(malla.vertices), np.asarray(malla.triangles)
    malla.remove_triangles_by_mask(~(np.abs(V[F].mean(1) - c) <= h).all(1))
    malla.remove_unreferenced_vertices()
    if not len(malla.triangles):
        return None
    grupo, cuantos, area = malla.cluster_connected_triangles()            # fuera las migajas sueltas
    area = np.asarray(area)
    malla.remove_triangles_by_mask((area < 0.003 * area.sum())[np.asarray(grupo)])
    malla.remove_unreferenced_vertices()
    colores = np.asarray(malla.vertex_colors)
    if colores.size and colores.max() > 1.5:
        malla.vertex_colors = o3d.utility.Vector3dVector(np.clip(colores / 255.0, 0, 1))
    malla = malla.filter_smooth_taubin(number_of_iterations=3)
    malla.compute_vertex_normals()
    return malla


def _bilineal(img, u, v):
    alto, ancho = img.shape[:2]
    u, v = np.clip(u, 0, ancho - 1.001), np.clip(v, 0, alto - 1.001)
    x, y = u.astype(np.int64), v.astype(np.int64)
    a, b = (u - x)[:, None], (v - y)[:, None]
    arriba = img[y, x] * (1 - a) + img[y, x + 1] * a
    abajo = img[y + 1, x] * (1 - a) + img[y + 1, x + 1] * a
    return arriba * (1 - b) + abajo * b


def _vistos(puntos, normales, fr, prof, escena, candidatos=None):
    """De los puntos pedidos, cuáles ve de verdad esa foto.
    Devuelve (índices, u, v, puntaje, qué tan de frente) de los visibles."""
    _R, t = _camara(fr)
    ancho, alto = _tamano(fr)
    u, v, z = _proyectar(puntos, fr)
    vista = t - puntos
    dist = np.linalg.norm(vista, axis=1)
    frente = np.abs((normales * vista).sum(1)) / np.maximum(dist, 1e-6)
    dentro = (z > 0.05) & (u > 1) & (u < ancho - 2) & (v > 1) & (v < alto - 2) & (frente > 0.2)
    puntaje = np.where(dentro, (frente * fr["fx"] / np.maximum(z, 0.05)) ** 2, 0.0)
    idx = np.nonzero(dentro if candidatos is None else puntaje > candidatos)[0]
    if len(idx):                                            # ¿la misma pieza lo tapa?
        rayos = np.concatenate([np.broadcast_to(t, (len(idx), 3)), puntos[idx] - t], 1).astype(np.float32)
        llega = escena.cast_rays(o3c.Tensor(rayos))["t_hit"].numpy()
        idx = idx[llega >= 1 - 0.004 / dist[idx]]
    # ¿lo confirma la profundidad? (una mano, una persona u otra cosa delante no están en la superficie)
    if prof is not None and len(idx):
        d, (fx, fy, cx, cy), fr_d = prof
        ud, vd, zd = _proyectar(puntos[idx], dict(fr_d, fx=fx, fy=fy, cx=cx, cy=cy))
        dh, dw = d.shape
        iu, iv = np.clip(np.rint(ud).astype(int), 0, dw - 1), np.clip(np.rint(vd).astype(int), 0, dh - 1)
        medido = d[iv, iu] * 0.001
        idx = idx[(medido > 0) & (np.abs(medido - zd) < 0.015)]
    return idx, u[idx], v[idx], puntaje[idx], frente[idx]


def _girar(w):
    """Matriz de giro de un vector de rotación."""
    return cv2.Rodrigues(np.asarray(w, float))[0]


def _alinear_fotos(puntos, normales, fotos, escena, cuantos=25000):
    """Acomoda la posición de cada foto para que todas vean lo mismo en el mismo punto de la pieza.
    La posición que da ARKit trae un error de uno o dos milímetros: varios píxeles, y las líneas salen dentadas."""
    if len(fotos) < 3:
        return fotos
    rng = np.random.default_rng(3)
    sel = rng.choice(len(puntos), min(cuantos, len(puntos)), replace=False)
    P3, N3 = puntos[sel], normales[sel]
    datos = []
    for fr, prof in fotos:
        gris = cv2.imread(fr["jpg"], cv2.IMREAD_GRAYSCALE)
        ancho, alto = _tamano(fr)
        f = min(1.0, 960.0 / ancho)
        chica = cv2.resize(gris, (int(round(ancho * f)), int(round(alto * f))), interpolation=cv2.INTER_AREA)
        idx, _u, _v, peso, _f = _vistos(P3, N3, fr, prof, escena)
        T0 = P.pose_matrix(fr)
        datos.append({"img": chica.astype(np.float32), "f": f, "idx": idx, "peso": peso, "fr": fr,
                      "T": T0.copy(), "T0": T0, "gan": (1.0, 0.0)})

    def leer(d, img, gx=None, gy=None):
        """Valor (y pendiente) de la foto donde caen sus puntos con la posición actual."""
        fr = d["fr"]
        pc = (P3[d["idx"]] - d["T"][:3, 3]) @ d["T"][:3, :3]
        z = np.maximum(-pc[:, 2], 0.05)
        u = (fr["fx"] * pc[:, 0] / z + fr["cx"] + 0.5) * d["f"] - 0.5
        v = (-fr["fy"] * pc[:, 1] / z + fr["cy"] + 0.5) * d["f"] - 0.5
        val = _bilineal(img[..., None], u, v)[:, 0]
        if gx is None:
            return val
        return val, _bilineal(gx[..., None], u, v)[:, 0], _bilineal(gy[..., None], u, v)[:, 0], pc, z

    for sigma in (3.0, 1.2):                                # primero lo grueso, luego lo fino
        for d in datos:
            d["b"] = cv2.GaussianBlur(d["img"], (0, 0), sigma)
            d["gx"] = cv2.Sobel(d["b"], cv2.CV_32F, 1, 0, ksize=3) / 8.0
            d["gy"] = cv2.Sobel(d["b"], cv2.CV_32F, 0, 1, ksize=3) / 8.0
        for _vuelta in range(3):
            suma, pesos = np.zeros(len(P3)), np.zeros(len(P3))
            for d in datos:                                 # el color «de consenso» de cada punto
                d["val"] = leer(d, d["b"])
                a, b = d["gan"]
                np.add.at(suma, d["idx"], d["peso"] * (a * d["val"] + b))
                np.add.at(pesos, d["idx"], d["peso"])
            consenso = suma / np.maximum(pesos, 1e-9)
            for d in datos:
                if len(d["idx"]) < 300:
                    continue
                c = consenso[d["idx"]]
                v0 = d["val"]
                a = float(np.clip(np.std(c) / max(np.std(v0), 1.0), 0.75, 1.35))    # brillo y contraste
                b = float(np.mean(c) - a * np.mean(v0))
                d["gan"] = (a, b)
                for _it in range(3):
                    val, gx, gy, pc, z = leer(d, d["b"], d["gx"], d["gy"])
                    r = a * val + b - c
                    x, y, fr = pc[:, 0], pc[:, 1], d["fr"]
                    fx, fy = fr["fx"] * d["f"], fr["fy"] * d["f"]
                    du = np.stack([fx / z, np.zeros_like(z), fx * x / z ** 2], 1)
                    dv = np.stack([np.zeros_like(z), -fy / z, -fy * y / z ** 2], 1)
                    dp = a * (gx[:, None] * du + gy[:, None] * dv)          # ∂residuo/∂punto en la cámara
                    J = np.concatenate([np.cross(pc, dp), dp], 1)           # respecto a (giro, traslado)
                    w = np.minimum(1.0, 12.0 / np.maximum(np.abs(r), 1e-6))
                    H = (J * w[:, None]).T @ J
                    g = (J * w[:, None]).T @ r
                    H += np.diag(np.diag(H) * 1e-3 + 1e-6)
                    paso = -np.linalg.solve(H, g)
                    D = np.eye(4)
                    D[:3, :3], D[:3, 3] = _girar(paso[:3]), paso[3:]
                    T = d["T"] @ np.linalg.inv(D)
                    # nunca lejos de donde la puso el iPhone
                    giro = np.degrees(np.arccos(np.clip((np.trace(d["T0"][:3, :3].T @ T[:3, :3]) - 1) / 2, -1, 1)))
                    if giro > 1.5 or np.linalg.norm(T[:3, 3] - d["T0"][:3, 3]) > 0.012:
                        break
                    d["T"] = T
    salida = []
    for d, (fr, prof) in zip(datos, fotos):
        salida.append((dict(fr, T=d["T"].T.reshape(-1).tolist()), prof))
    return salida


def _suavizado(puntos, donde, valores, celda=0.006):
    """Promedio suave (en una rejilla de unos milímetros) de unos valores conocidos solo en algunos puntos.
    Donde no hay ninguno cerca, el promedio de todos."""
    origen = puntos.min(0)
    celda = max(celda, float((puntos.max(0) - origen).max()) / 160.0)      # una caja enorme no llena la memoria
    n = np.floor((puntos.max(0) - origen) / celda).astype(np.int64) + 3

    def esquinas(p):
        q = (p - origen) / celda + 0.5
        i = np.floor(q).astype(np.int64)
        f = q - i
        for esquina in np.ndindex(2, 2, 2):
            w = np.prod(np.where(esquina, f, 1 - f), axis=1)
            yield np.ravel_multi_index((i + esquina).T, n, mode="clip"), w

    suma, peso = np.zeros((int(n.prod()), valores.shape[1])), np.zeros(int(n.prod()))
    for k, w in esquinas(donde):
        peso += np.bincount(k, w, len(peso))
        for c in range(valores.shape[1]):
            suma[:, c] += np.bincount(k, w * valores[:, c], len(peso))
    out, total = np.zeros((len(puntos), valores.shape[1])), np.zeros(len(puntos))
    for k, w in esquinas(puntos):
        out += suma[k] * w[:, None]
        total += peso[k] * w
    return np.where(total[:, None] > 1e-6, out / np.maximum(total, 1e-9)[:, None], valores.mean(0))


def _sh(n):
    """Base de armónicos esféricos (orden 2) de unas normales: con 9 números describe una luz suave."""
    x, y, z = n.T
    return np.stack([np.ones_like(x), x, y, z, x * y, x * z, y * z, x * x - y * y, 3 * z * z - 1], 1).astype(np.float32)


def _luz(obs, cuantos, vueltas=6):
    """Con la pieza en la mano la cámara y las luces están quietas: cada cara se ve más clara o más oscura según
    hacia dónde mira en ese momento. Estima esa luz (9 números) separándola del color propio de cada punto.
    obs: por foto, (índices de punto, brillo visto, _sh de su normal en la cámara, peso)."""
    luz = np.zeros(9)
    luz[0] = 1.0
    cuantas_obs = max(sum(len(Y) for _i, _b, Y, _w in obs), 1)
    for _ in range(vueltas):
        num, den = np.zeros(cuantos), np.zeros(cuantos)
        for i, b, Y, w in obs:                              # color propio de cada punto con esta luz
            s = np.clip(Y @ luz, 0.35, 2.0)
            num[i] += w * s * b
            den[i] += w * s * s
        propio = num / np.maximum(den, 1e-9)
        H, g = np.zeros((9, 9)), np.zeros(9)
        for i, b, Y, w in obs:                              # la luz que mejor explica lo visto
            J = Y * propio[i][:, None]
            H += (J * w[:, None]).T @ J
            g += (J * w[:, None]).T @ b
        freno = np.diag([0.0] + [1e-3] * 8) * np.trace(H) / 9
        luz = np.linalg.solve(H + freno + np.eye(9) * 1e-9, g)
        media = sum(float(np.clip(Y @ luz, 0.35, 2.0).sum()) for _i, _b, Y, _w in obs) / cuantas_obs
        luz /= max(media, 1e-6)                             # en promedio no aclara ni oscurece
    return luz


def _colorear(puntos, normales, base, fotos, escena, luz_fija=False, avance=lambda f: None):
    """Color (0–1, RGB) de cada punto, tomado de la foto que lo ve más de cerca y de frente (así queda nítido).
    Para que no se note dónde cambia de una foto a otra (la luz no es igual desde cada lado), el brillo general
    de lo que pone cada foto se empareja con el promedio de todas las que ven esa zona.
    luz_fija: la pieza se giró frente a la cámara (en la mano); antes se descuenta cómo le daba la luz.
    fotos: [(fr, toma de profundidad que confirma lo que se ve, o None)]."""
    color, mejor = base.copy(), np.zeros(len(puntos))
    fuente = np.full(len(puntos), -1)                     # qué foto puso el color de cada punto
    algunos = np.arange(0, len(puntos), max(1, len(puntos) // 40_000))     # para el promedio bastan algunos
    vistas = []                                           # (foto, puntos, color visto, peso) de los «algunos»
    for k, (fr, prof) in enumerate(fotos):
        avance(k / len(fotos))
        img = cv2.imread(fr["jpg"], cv2.IMREAD_COLOR)
        if img is None:
            continue
        ancho, alto = _tamano(fr)
        if img.shape[1] != ancho:
            img = cv2.resize(img, (ancho, alto))
        en_algunos = _vistos(puntos[algunos], normales[algunos], fr, prof, escena)
        idx, u, v, puntaje, _f = _vistos(puntos, normales, fr, prof, escena, mejor * 1.05)
        ganancia = 1.0
        quienes = algunos[en_algunos[0]]
        if len(quienes) > 50:                                 # iguala la exposición entre fotos
            muestra = _bilineal(img, en_algunos[1], en_algunos[2])[:, ::-1] / 255.0
            ganancia = float(np.clip(np.median(base[quienes].mean(1) / np.maximum(muestra.mean(1), 0.03)), 0.85, 1.18))
            vistas.append((k, en_algunos[0], np.clip(muestra * ganancia, 0, 1).astype(np.float32),
                           en_algunos[4].astype(np.float32)))
        if len(idx):
            color[idx] = np.clip(_bilineal(img, u, v)[:, ::-1] / 255.0 * ganancia, 0, 1)
            mejor[idx] = puntaje
            fuente[idx] = k
    sombra = {}
    if luz_fija and len(vistas) > 8:
        def en_camara(k, idx):                              # normales como las ve la cámara de esa foto
            return _sh(normales[idx] @ _camara(fotos[k][0])[0])
        obs = [(i, m.mean(1), en_camara(k, algunos[i]), f ** 2) for k, i, m, f in vistas]
        luz = _luz(obs, len(algunos))
        for k in np.unique(fuente[fuente >= 0]):
            suyos = np.nonzero(fuente == k)[0]
            color[suyos] = np.clip(color[suyos] / np.clip(en_camara(k, suyos) @ luz, 0.5, 1.8)[:, None], 0, 1)
        sombra = {k: np.clip(Y @ luz, 0.5, 1.8)[:, None] for (k, *_), (_i, _b, Y, _w) in zip(vistas, obs)}
    suma, peso = np.zeros((len(algunos), 3)), np.zeros(len(algunos))
    for k, i, m, frente in vistas:
        w = frente ** 8                                     # la referencia es como se ve de frente
        suma[i] += np.clip(m / sombra.get(k, 1.0), 0, 1) * w[:, None]
        peso[i] += w
    promedio = suma / np.maximum(peso, 1e-9)[:, None]
    nivelado = color.copy()
    for k in np.unique(fuente[fuente >= 0]):
        suyos = np.nonzero(fuente == k)[0]
        datos = np.nonzero((peso > 0) & (fuente[algunos] == k))[0]
        if len(datos):
            dif = promedio[datos] - color[algunos[datos]]
            nivelado[suyos] = color[suyos] + _suavizado(puntos[suyos], puntos[algunos[datos]], dif)
    return np.clip(nivelado, 0, 1)


def _repartir(cuantas, maximo):
    if len(cuantas) <= maximo:
        return cuantas
    return [cuantas[i] for i in np.linspace(0, len(cuantas) - 1, maximo).astype(int)]


def detallar_caja(meta, frames, zona, fotos_hr=(), mano=False, avance=lambda f, t: None):
    """(puntos del mundo, colores 0–1, separación en m) de lo que hay dentro de la caja, o None si no alcanza."""
    dw, dh = int(meta["depthWidth"]), int(meta["depthHeight"])
    c, h = np.asarray(zona["centro"], float), np.asarray(zona["medio"], float)
    voxel = 0.001 if mano else 0.002
    leidas = []
    avance(0.0, "leyendo las tomas")
    for fr in _repartir(_cercanas(frames, c, h), MAX_TOMAS):
        r = _lecturas(fr, dw, dh, c, h)
        if r is not None and len(r[2]) >= 50:
            leidas.append((fr,) + r)
    if len(leidas) < 3:
        return None
    # con la pieza en la mano el giro de cada toma ya se calculó; recorriendo hay que quitar la deriva
    avance(0.1, "juntando las tomas")
    T = [np.eye(4)] * len(leidas) if mano else _alinear([p for _fr, _d, _k, p in leidas], c)
    tomas = []
    for k, (fr, d, K, _p) in enumerate(leidas):
        pose = T[k] @ P.pose_matrix(fr)
        tomas.append((dict(fr, T=pose.T.reshape(-1).tolist()), d, K, pose))
    avance(0.25, "formando la superficie")
    malla = _superficie(tomas, voxel, c, h)
    if malla is None:
        return None
    avance(0.4, "repartiendo los puntos")
    area = malla.get_surface_area()
    paso = max(PASO, math.sqrt(area / MAX_PUNTOS))
    o3d.utility.random.seed(5)
    nube = malla.sample_points_uniformly(int(area / paso ** 2 * 2.5) + 500)
    nube = nube.voxel_down_sample(paso)
    puntos = np.asarray(nube.points)
    normales = np.asarray(nube.normals)
    normales = normales / np.maximum(np.linalg.norm(normales, axis=1, keepdims=True), 1e-9)
    base = np.asarray(nube.colors)

    # fotos para el color: las de las tomas (confirmadas con su profundidad) y las de 12 MP, si llegaron
    fotos = [(fr, (d, K, fr)) for fr, d, K, _pose in _repartir(tomas, MAX_FOTOS)]
    if fotos_hr:
        originales = np.array([fr.get("t", np.nan) for fr, _d, _k, _p in leidas], float)
        for foto in _repartir(_cercanas(list(fotos_hr), c, h), 40):
            if "t" not in foto or not np.isfinite(originales).any():
                continue
            k = int(np.nanargmin(np.abs(originales - float(foto["t"]))))
            if abs(originales[k] - float(foto["t"])) > 1.0:
                continue
            pose = T[k] @ P.pose_matrix(foto)                  # la misma corrección de deriva que su toma vecina
            corregida = dict(foto, T=pose.T.reshape(-1).tolist())
            fotos.append((corregida, (tomas[k][1], tomas[k][2], tomas[k][0])))
    # las movidas no aportan nitidez
    nitidez = np.array([P.sharpness(fr["jpg"]) * (1.0 if _tamano(fr)[0] < 3000 else 4.0) for fr, _ in fotos])
    if len(fotos) > 8:
        fotos = [f for f, s in zip(fotos, nitidez) if s >= 0.45 * np.median(nitidez)]
    escena = o3d.t.geometry.RaycastingScene()
    escena.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(malla))
    avance(0.5, "acomodando las fotos")
    fotos = _alinear_fotos(puntos, normales, fotos, escena)
    color = _colorear(puntos, normales, base, fotos, escena, mano, lambda f: avance(0.65 + 0.35 * f, "dando color"))
    return puntos, color, paso


def detallar(meta, frames, zonas, fotos_hr=(), mano=False, avance=lambda f, t: None, log=print):
    """Reconstruye fino cada caja. Devuelve (nube, cajas que quedaron en fino, separación mínima en m).
    Una caja que no se puede reconstruir se queda con la nube normal y no impide terminar."""
    total = o3d.geometry.PointCloud()
    hechas, paso_min = [], None
    for k, zona in enumerate(zonas):
        nombre = zona.get("nombre", f"Pieza {k + 1}")
        def de_esta(f, texto, k=k, nombre=nombre):
            avance((k + f) / len(zonas), f"Detalle fino de {nombre}: {texto}")

        try:
            r = detallar_caja(meta, frames, zona, fotos_hr, mano, de_esta)
        except Exception as e:      # noqa: BLE001 — el detalle es un extra: sin él la nube sale como siempre
            log(f"  {nombre}: sin detalle fino ({str(e).splitlines()[0][:150]})", flush=True)
            continue
        if r is None:
            log(f"  {nombre}: muy pocas lecturas de cerca para el detalle fino", flush=True)
            continue
        puntos, colores, paso = r
        if hechas:                                          # cajas encimadas: no repetir puntos
            nuevos = ~P.en_zonas(puntos, hechas)
            puntos, colores = puntos[nuevos], colores[nuevos]
        parte = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(puntos))
        parte.colors = o3d.utility.Vector3dVector(colores)
        total += parte
        hechas.append(zona)
        paso_min = paso if paso_min is None else min(paso_min, paso)
        log(f"  {nombre}: {len(puntos):,} puntos cada {paso * 1000:.1f} mm", flush=True)
    return total, hechas, paso_min
