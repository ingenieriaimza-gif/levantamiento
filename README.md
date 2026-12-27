# Levantamiento 3D — escáner LiDAR propio para iPhone

App propia que usa directamente el sensor LiDAR del iPhone (ARKit) para crear nubes de puntos
con color, en metros reales, y guardarlas como PLY.

## Qué hace la versión 0.9 (0.9.4)

- **Encuadrar objeto** (0.9.4): toca el objeto y queda dentro de una caja; dentro se graba a 2 mm y el nivel «Objeto»
  crea un STL detallado y un STEP ligero solo de lo de adentro.
- **Revisar con Claude** (0.9.4, opcional): el iPhone calcula qué lados faltan y, si guardas tu clave de la API de
  Anthropic, Claude mira unos recortes del objeto y te dice cómo completarlo.
- **Ojos de Claude en la PC**: la herramienta `objeto` del conector entrega la malla del objeto sin la mesa y sus fotos
  para redibujarlo en SolidWorks (requiere modo de prueba activo antes de escanear).

- **Interfaz al estilo de Apple** (0.9.3, app del iPhone): todo el HUD usa materiales del sistema (vidrio esmerilado con
  borde fino), esquinas continuas, símbolos SF, zonas de toque de 44 pt, texto que sigue el tamaño de letra del
  sistema, vibraciones suaves (`sensoryFeedback`) y animaciones `.snappy`. El botón de escanear es como el de la cámara de
  iOS (aro blanco con círculo rojo que pasa a cuadrito), los textos de estado son cortos (la explicación va en un aviso
  aparte), *Ajustes* y *Mis escaneos* son listas nativas (deslizar para borrar, menú «···» por archivo) y los estados vacíos,
  sin cámara o sin LiDAR usan `ContentUnavailableView` con un botón a Ajustes.
- **Estabilidad** (0.9.3): `SystemHealth.swift` vigila la memoria disponible y el calor del iPhone; si bajan, la vista en
  vivo se aligera (menos puntos, menos cuadros por segundo) y, en nivel crítico, se libera la capa fina y se deja de
  sumar al mapa en vivo (el escaneo sigue guardando cuadros). Se descartan los cuadros de ARKit con pose o
  intrínsecos no finitos (un `NaN` convertido a entero detiene la app en Swift), la cámara se reinicia sola si ARKit
  falla (hasta 3 veces por minuto), hay pantalla propia si se negó el permiso de cámara, se maneja la interrupción de
  la sesión (llamada, Siri, otra app) con reubicación, y el visor 3D y la lista de escaneos ya no trabajan en el hilo
  principal (armar la geometría y medir carpetas).
- **Capturas automáticas**: `compilar-prueba.yml` también compila para el simulador de iOS y toma una captura de cada
  pantalla con datos de ejemplo (`Levanta/DemoMode.swift`, argumento de arranque `-levanta-demo <pantalla>`; en la app
  normal no hace nada). Quedan en la rama `resultado-capturas`.
- **Dónde se procesa el escaneo**: antes de empezar, abajo hay un selector «Procesar en la PC | Procesar en el iPhone».
  - **En la PC** (por defecto): igual que siempre; el iPhone manda los cuadros a la PC y ella arma el modelo.
  - **En el iPhone**: escaneas sin PC, guardas los cuadros en el teléfono y, al terminar («Terminar y crear el STEP
    en el iPhone»), la app crea un modelo **STEP** y, junto a él, un **STL** con las mismas caras. El STEP lo puedes
    abrir con un botón en **eDrawings** (u otra app que abra STEP: iOS muestra la lista corta y eliges); los dos
    se comparten con la hoja de compartir de iOS (WhatsApp, Archivos, AirDrop, correo).
- **Niveles de detalle del STEP**: Ligero (~15 mil caras), Normal (~50 mil) y Detallado (~150 mil).
  Con el escaneo sintético de prueba (14 m²) el error mediano contra la forma real fue de 0.5, 0.6 y 0.8 mm.
  Tarda de segundos a unos minutos según el escaneo y el iPhone; la app debe seguir abierta.
- **Modelo desde un escaneo guardado**: en *Mis escaneos*, cada carpeta de cuadros tiene el botón del cubo
  («Crear modelo STEP y STL»; se puede repetir con otro nivel de detalle mientras no borres la carpeta). Los
  modelos aparecen en la lista como STEP y STL, con su botón de compartir (el STEP también con «abrir en eDrawings»).
- **Qué es ese STEP**: una superficie hecha de triángulos planos (AP214, en mm, Y hacia arriba), no un sólido
  paramétrico. Se abre en CAD como cuerpos de superficie (uno por cada pieza conexa del escaneo) para medir,
  tomar referencias o encimar un diseño. Se comprobó con OpenCASCADE y en SolidWorks (entra como «conjunto de
  superficies»), pero **SolidWorks tarda mucho en abrirlo**: cada triángulo es una cara plana que hay que crear y
  coser (con 48 mil caras se tarda minutos). Para SolidWorks usa el STL (siguiente punto) o el nivel Ligero.
- **STL para SolidWorks** (0.9.1): cada modelo se guarda también como STL binario, en mm, con los mismos ejes y
  exactamente las mismas caras que el STEP (84 + 50 bytes por triángulo). SolidWorks lo abre como malla en
  segundos: *Archivo › Abrir › tipo STL › Opciones › importar como malla*, en milímetros.
- **Ver el modelo en el iPhone** (0.9.2): en *Mis escaneos*, los STL (y los STEP que tienen su STL al lado) tienen el botón
  «Ver en 3D», un visor dentro de la app (un dedo gira, dos dedos acercan) que no depende de otra aplicación. Se agregó
  porque eDrawings para iOS puede abrir un STEP de caras planas sin dibujar nada (no se puede probar desde aquí; su lista
  oficial de formatos incluye STEP pero no STL). `StlReader` (en `StlExport.swift`) lee el STL de la app y la prueba de
  GitHub comprueba que devuelve la misma malla y que rechaza archivos cortados.
- **Vista en vivo más fina** (0.9.2): los puntos mientras escaneas son **puntitos de tamaño fijo** (radio ~1 px, como en el
  visor de nube de puntos de la PC), con el **color real** de la cámara. En el icono de la PC (arriba) → «Vista en vivo» se
  elige el color (real o «qué falta»), el tamaño de los puntos (finos, normales, gruesos = la capa pintada de antes) y el
  fondo. Detalles:
  - SceneKit toma el color por vértice como lineal, no sRGB: sin convertirlo todo salía aclarado hacia blanco (los
    puntos se veían blancos y los de cobertura no coincidían con la leyenda). Ahora se convierte (y en color real se
    refuerza un poco la saturación).
  - **Fondo**: la imagen de la cámara se atenúa (por defecto) o se oculta para que los puntos de color se distingan
    de la pared (si no, el punto es del mismo color que la imagen de atrás). Botón del sol/luna en la barra superior.
  - **Con la PC** el mapa del iPhone ahora es de **1 cm** (antes 2 cm) leyendo 1 de cada 4 píxeles de profundidad: cada
    celda recibe las mismas lecturas por cuadro que una de 5 mm con todos los píxeles, así que la cobertura y el
    avance de las piezas se miden igual. El botón del sello de la barra superior alterna el color.
  - Durante el escaneo se ve en la parte de abajo si se procesa en el iPhone o en la PC (el selector solo está antes de
    empezar y queda fijo mientras haya un escaneo; para cambiarlo hay que borrar el escaneo actual).
- Código del modelado: `Levanta/ModelPipeline.swift` (lectura de cuadros, TSDF, malla, simplificación, STEP).
  Prueba en una Mac con un escaneo sintético: `pruebas_ios/` (la corre GitHub en cada rama que no sea `main`).

## Versión 0.4

- **Cuadros RGB-D:** mientras escaneas, la app guarda cuadros clave (foto, profundidad, confianza y
  posición exacta del iPhone) cada ~7 cm de avance o 6° de giro. Al pulsar Guardar se empaquetan en
  uno o varios `.zip` de hasta 24 MB (en *Mis escaneos*) para compartirlos.
- **Fusión de alta calidad** (`tools/procesar_rgbd.py`): combina todas las vistas en un volumen TSDF
  y exporta nube E57 para ReCap/Navisworks, malla con color en PLY y malla STL en mm para SolidWorks.
- Corrección del centro óptico al cambiar de resolución (evitaba un desplazamiento de ~2 mm a 1 m).

### Modelo con aspecto fotográfico

Además de la nube y la malla, el procesamiento pega las fotos de los cuadros RGB-D sobre la malla
(`tools/texturizar.py`): cada triángulo toma la foto que lo ve más de frente, de cerca, nítida y sin
obstrucciones. Sale en `modelo_texturizado.usdz` (se abre directo en el iPhone, con giro y realidad
aumentada), `modelo_texturizado.glb` (web, Blender) y `obj/` (OBJ + texturas, Z arriba).

### Exactitud medida en un espacio simulado (skid con tubería, ruido realista de LiDAR)

| | Nube en vivo | Fusión RGB-D |
|---|---|---|
| Error mediano a la superficie real | 3.6 mm | 1.1 mm |
| 95 % de los puntos | 12.3 mm | 5.8 mm |
| Diámetro tubo 2" (50.8 mm) | −5.1 mm | +0.3 mm |
| Diámetro tubo 3" (76.2 mm) | +5.6 mm | +1.4 mm |

Prueba reproducible: `python3 tools/sintetico.py --salida sim/paquete` y luego
`python3 tools/procesar_rgbd.py sim/paquete --salida sim/salida`.
En un escaneo real el error dependerá además de la deriva del seguimiento y de los reflejos.

## Versiones anteriores

### 0.3

- Más detalle: lee todos los píxeles del LiDAR, ~11 cuadros por segundo, vóxeles de 2, 3 y 5 mm, y profundidad sin suavizar por defecto.
- Icono propio y nombre "Levantamiento 3D".

- **Modo cobertura:** puntos en rojo (1 lectura), ámbar (2–3) y verde (4 o más). Lo que no tiene puntos, falta.
- **Mira con distancia en vivo:** verde hasta 1.5 m, ámbar hasta 3 m, rojo más lejos.
- **Revisar 3D:** al pausar, la nube se gira y acerca con los dedos, con vistas de planta y frente y medidas generales.

- Lee la profundidad del LiDAR ~8 veces por segundo y la convierte en puntos 3D con color.
- Acumula los puntos en una rejilla de vóxeles (0.5–3 cm): un punto promedio por cubito, sin duplicados.
- Muestra la nube creciendo en vivo sobre la cámara, para ver qué zonas faltan.
- Filtros de ruido: solo puntos de alta confianza, distancia máxima y lecturas mínimas por punto.
- Guarda en PLY binario (x, y, z en metros, Y hacia arriba, + RGB) en la carpeta *Escaneos*,
  visible en la app Archivos y compartible a Claude, AirDrop, correo, etc.

## Cómo se compila (sin Mac)

Cada vez que se sube un cambio a la rama `main` de GitHub, GitHub Actions compila la app en una
Mac en la nube y publica `Levanta.ipa` en la sección **Releases** del repositorio.

## Cómo instalarla en tu iPhone desde Windows

1. Descarga **Sideloadly** desde https://sideloadly.io e instálalo en tu PC.
   Sideloadly pide tener iTunes e iCloud instalados (las versiones descargadas de apple.com).
2. Descarga `Levanta.ipa` desde **Releases** del repositorio.
3. Conecta el iPhone por cable a la PC y acepta "Confiar en esta computadora".
4. Abre Sideloadly, arrastra `Levanta.ipa`, escribe tu Apple ID y pulsa **Start**.
5. En el iPhone:
   - Ajustes → Privacidad y seguridad → **Modo de desarrollador** → activar (el iPhone se reinicia).
   - Ajustes → General → **VPN y gestión de dispositivos** → tu Apple ID → **Confiar**.
6. Abre Levanta y permite el acceso a la cámara.

Con Apple ID gratuito la app deja de abrir a los 7 días: vuelve a hacer el paso 4 (tus escaneos
guardados se conservan). Con una cuenta de Apple Developer ($99 USD/año) dura un año.

## Consejos de escaneo

- Muévete despacio y a 0.5–3 m de las superficies; el error crece a más distancia.
- Recorre cada zona desde dos ángulos para que cada punto tenga 2+ lecturas.
- Evita vidrios, espejos y superficies negras brillantes.

## Estructura

- `Levanta/ScanEngine.swift` — captura LiDAR, vóxeles, vista previa y exportación PLY.
- `Levanta/ContentView.swift` — interfaz.
- `project.yml` — proyecto de Xcode (se genera con XcodeGen).
- `.github/workflows/build.yml` — compilación en la nube.
