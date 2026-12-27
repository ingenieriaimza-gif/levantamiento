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
    print(f"@@PROGRESO|{f:.3f}|{texto}", flush=True)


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
    kp, des = sift.detectAndCompute(gris, m)
    if des is None or not len(kp):
        return np.zeros((0, 3)), np.zeros((0, 128), np.float32)
    p = np.array([k.pt for k in kp])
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
        return nube_de(depth_m, m, chica, K, self.voxel), rasgos(bgr, depth_m, m, K, self.sift), m, piel

    def agregar(self, pc, detalle):
        """Matriz cámara (OpenCV) -> pieza de esta toma, o None si no encajó."""
        if pc is None or len(pc.points) < 200:
            return None
        P, des = detalle
        modelo, voxel = self.modelo, self.voxel
        nueva_clave = False
        if modelo is None:
            modelo, T, nueva_clave = o3d.geometry.PointCloud(pc), np.eye(4), True
        else:
            # con las últimas tomas guardadas; si no alcanza, con todas (la pieza volvió a una cara ya vista)
            Tr, n = por_rasgos(P, des, self.banco_P[-2500:], self.banco_des[-2500:], self.rng)
            if n < 10 and len(self.banco_P) > 2500:
                paso = max(1, len(self.banco_P) // 6000)
                Tr2, n2 = por_rasgos(P, des, self.banco_P[::paso], self.banco_des[::paso], self.rng)
                if n2 > n:
                    Tr, n = Tr2, n2
            if Tr is not None and n >= 8:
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
                if (ajuste < 0.6 or error > 0.0025) and (not self.vivo or self.perdidas % 6 == 0):
                    self.buscadas += 1
                    T2, a2, e2 = _icp(pc, modelo, _buscar(pc, modelo, voxel))
                    if a2 > max(ajuste, 0.65) and e2 <= 0.0022:
                        T, ajuste, error = T2, a2, e2
                if ajuste < 0.55 or error > 0.0026:
                    self.perdidas += 1
                    return None
            e = reg.evaluate_registration(pc, modelo, 0.004, T)
            nueva_clave = e.fitness < 0.93 or not self.claves or np.arccos(np.clip(
                (np.trace(self.claves[-1][:3, :3].T @ T[:3, :3]) - 1) / 2, -1, 1)) > np.radians(8)
            modelo += o3d.geometry.PointCloud(pc).transform(T)
            modelo = modelo.voxel_down_sample(voxel)
        self.modelo, self.ultima = modelo, T
        self.encajadas += 1
        if nueva_clave and len(P):
            self.claves.append(T)
            self.banco_P = np.vstack([self.banco_P, P @ T[:3, :3].T + T[:3, 3]])
            self.banco_des = np.vstack([self.banco_des, des])
        return T

    def pocas_marcas(self):
        return self.encajadas > 15 and self.con_rasgos < 0.5 * (self.encajadas - 1)


def pose_mundo(T):
    """Cámara (ARKit) en el mundo de la pieza: primera toma orientada, luego lo que giró."""
    return PRIMERA @ CV @ T @ CV


AVISO_MARCAS = ("La pieza tiene pocos detalles visibles. Pégale pedacitos de cinta de colores o hazle rayas "
                "con plumón, en varias caras.")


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
    utiles = 0
    for k, fr in enumerate(cuadros):
        nombre = os.path.join(carpeta, "frames", f"{int(fr['i']):06d}")
        bgr = cv2.imread(nombre + ".jpg", cv2.IMREAD_COLOR)
        d = np.fromfile(nombre + ".depth", dtype="<u2")
        if bgr is None or d.size != dw * dh:
            continue
        d = d.reshape(dh, dw).astype(np.float32) * escala
        listo = seg.preparar(fr, bgr, d)
        if listo is None:
            continue
        utiles += 1
        pc, detalle, m, piel = listo
        T = seg.agregar(pc, detalle)
        if T is not None:
            poses[k] = T
            datos[k] = (fr, bgr, d, m, piel)
        if k % 5 == 0:
            avance(0.40 * k / len(cuadros), f"Armando los giros ({k + 1} de {len(cuadros)})")
    modelo = seg.modelo
    print(f"Pieza en la mano: {len(poses)} de {utiles} tomas encajaron ({seg.con_rasgos} por marcas visibles, "
          f"{seg.buscadas} se buscaron desde cero)", flush=True)
    if len(poses) < 10:
        raise ValueError("No se pudo seguir el giro de la pieza. Gírala más despacio, que ocupe buena parte de la "
                         "pantalla y tápala lo menos posible con los dedos.")
    if seg.pocas_marcas():
        # sin detalles, los giros salen mal y el modelo sería falso: mejor decirlo que entregarlo
        raise ValueError(AVISO_MARCAS + " Después escanéala otra vez.")

    sal = os.path.join(carpeta, "mano_procesado")
    shutil.rmtree(sal, ignore_errors=True)
    os.makedirs(os.path.join(sal, "frames"))
    lineas = []
    for n, (k, T) in enumerate(sorted(poses.items())):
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
        lineas.append(json.dumps({"i": n, "t": fr.get("t", n), "fx": fr["fx"], "fy": fr["fy"], "cx": fr["cx"],
                                  "cy": fr["cy"], "w": fr["w"], "h": fr["h"], "T": Tw.T.ravel().tolist(), "kf": True}))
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


def main():
    carpeta, resto = sys.argv[1], sys.argv[2:]
    try:
        sal = preparar(carpeta)
    except (ValueError, OSError, KeyError) as e:
        print(f"ERROR: {e}", flush=True)
        return 2
    # mismas opciones que un escaneo normal, con vóxel de pieza y sin corregir deriva (las poses ya son exactas)
    for k in ("--voxel", "--lecturas"):
        if k in resto:
            i = resto.index(k)
            del resto[i:i + 2]
    sys.argv = ["procesar_rgbd.py", sal, "--voxel", "0.002", "--lecturas", "3", "--sin-alinear"] + resto
    import procesar_rgbd
    return procesar_rgbd.main()


if __name__ == "__main__":
    sys.exit(main())
