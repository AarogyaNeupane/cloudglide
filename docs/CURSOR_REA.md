# Cursor y anotaciones de Skydive en macOS

Inspección estática del 14 de diciembre de 2026 sobre Skydive 26.1213.1002518 para arm64. La pregunta era cómo comunicar dónde va a actuar el asistente, distinguir un clic de un movimiento y explicar lo ocurrido sin robar el foco.

## Evidencia y alcance

REA abrió `~/.codex/skydive/Skydive.app/Contents/MacOS/Skydive`. El SHA-256 fue `c6dfa0abf5501b8c53484a120be7c5f487249180c50e381c9316dc7205dcf172`. La evidencia de `inspect_macho` fue `ev_d6d50ab4687ba950c797ab39ed5762a8ceb99db61335634014fe7d4d1f0206b6`. Confirma importaciones de AppKit, Core Graphics y QuartzCore, entre ellas NSPanel, NSCursor, CAShapeLayer y CATextLayer. El inventario puede omitir símbolos eliminados durante la compilación.

Para vincular esas dependencias con funciones concretas usé `otool`, el ensamblador ARM64, las referencias de selectores de Objective-C y los descriptores de campos Swift del mismo archivo. Las direcciones de instrucciones son virtuales, previas a ASLR. Los desplazamientos de campos y cadenas se cuentan desde el inicio del archivo. Los identificadores de REA documentan el artefacto y sus importaciones. Las asociaciones de llamadas y campos que siguen provienen de la inspección complementaria.

## Qué se pudo comprobar

| Pregunta | Evidencia observada | Alcance |
| --- | --- | --- |
| ¿El cursor toma el foco? | `SharedControlCursorPanel` y el panel interno de `DesktopDrawingOverlay` heredan de NSPanel. Los métodos `canBecomeKeyWindow` y `canBecomeMainWindow` devuelven cero en ambos paneles. Las parejas de direcciones son `0x100565adc` y `0x100565ae4`, `0x100a7eb20` y `0x100a7eb28`. | Ninguno de esos paneles puede ser la ventana principal ni recibir foco de teclado. Esto por sí solo no demuestra que todos los clics los atraviesen. |
| ¿Cómo se anima? | En `0x10056f94c` se lee el desplazamiento de `SkydiveCursorView.link` desde `0x101059918`. Si ya hay un objeto, se retorna. En la otra rama se solicita `displayLinkWithTarget:selector:` con `tick` en `0x10056f97c`, se añade al bucle principal en modos comunes en `0x10056f9bc` y se guarda en `0x10056f9cc`. `tick` en `0x100571290` llama a `0x100570f10`, que consulta `CACurrentMediaTime`. | Hay un camino de animación sincronizado con el refresco de la pantalla. La frecuencia real requiere medición. |
| ¿Cómo se dibuja? | `SkydiveCursorView.initWithFrame:` en `0x100570074` crea una CAGradientLayer, una CALayer y varias CAShapeLayer. Los campos incluyen `fill`, `sprite`, `ink`, `outsideGlass`, `silhouette` y `rings`. Aparecen consultas a `accessibilityDisplayShouldReduceMotion` en `0x100570480` y a `accessibilityDisplayShouldReduceTransparency` en `0x100571494`. | Hay tratamiento explícito de presentación y accesibilidad. Se desconocen los resultados visuales de cada combinación. |
| ¿Qué distingue un clic de un desplazamiento? | Los campos Swift de `SkydiveCursorMotion` en `0xe6f4b0` incluyen `segments`, `gesture`, `press`, `burst`, `centerVelocity`, `tail` y `reduced`. `SkydiveCursorFrame` en `0xe6f618` incluye posición, opacidad, ondas, presión, escala, estiramiento, eje y estela. `Ripple` en `0xe6f6d4` tiene posición y progreso. | Es compatible con animar las ondas de cada clic independientemente de la próxima posición. Los campos no especifican la ecuación ni el tiempo exacto. |
| ¿Puntero real o dibujado? | `SharedControlCursors` en `0xe6f0f4` distingue `agent`, `user`, `agentDisplay`, `generation`, `returnTask` y `timedMove`. El texto de ajustes en `0xeb7600` distingue el control del cursor del sistema de los estilos que dejan el puntero estacionado. | La interfaz describe varios modos. Dibujar un cursor adicional en Cloudglide no aísla los eventos físicos de ratón. |
| ¿Se puede anotar y mostrar texto? | `DesktopDrawing` en `0xe7b1e0` registra puntos, tamaño de imagen, ID, colores, grosor, texto y tipografía. `Kind` en `0xe7b2b0` enumera caja, relleno, rectángulo, línea, círculo, arco, polilínea, etiqueta y `platter`. `DrawingLabelLayer` hereda de CATextLayer. El texto en `0xec9650` describe tamaños de dibujo y clics en píxeles de imagen. | Preservar el tamaño de la imagen al obtener la posición en puntos es importante con Retina y varias pantallas. |
| ¿Dónde va la conversación? | `InkPlatter` en `0xe7c440` tiene cuerpo, punto, colores, tamaño de fuente, multilínea y entrada. `ActivityPlatter` en `0xe65520` registra ancho máximo, atajo de parada, expandir, detener y reducción de movimiento. | Hay superficies distintas para actividad y anotación. Falta evidencia para afirmar que cada respuesta hablada se adjunte al cursor o que ese sea su único destino. |

Las instrucciones incluidas cerca de `0xec7770` describen duraciones logarítmicas para movimientos locales normales, calibradas a 600 puntos. Para una velocidad explícita describen distancia dividida por velocidad. Es texto del producto, sin trazas de las duraciones ejecutadas.

## Decisiones sugeridas para Cloudglide

- Mantener la punta sobre las coordenadas de la acción. Ajustar la burbuja al borde visible sin desplazar el punto de clic. Mostrar una onda en la posición donde se emitió el clic y mantener separado el estado de verificación.
- Sincronizar el dibujo con la pantalla únicamente durante la animación. Al parar, cancelar la generación anterior, sus temporizadores y sus etiquetas. Respetar los ajustes de movimiento y transparencia.
- Reservar el teclado al editor de texto cuando se abre por decisión del usuario. Conservar el historial en la isla y usar mensajes breves junto al objetivo. Las anotaciones explicativas deben permitir seguir usando la app que está debajo.

## Cómo repetir la inspección

Con el mismo binario se pueden comprobar las direcciones anteriores sin ejecutarlo.

```sh
bin="$HOME/.codex/skydive/Skydive.app/Contents/MacOS/Skydive"
shasum -a 256 "$bin"
otool -ov "$bin" | grep -A 100 -E 'SharedControlCursorPanel|SkydiveCursorView|DesktopDrawingOverlay'
otool -tvV "$bin" | grep -A 32 -E '^0000000100(56f94c|571290|565adc|a7eb20)'
otool -v -s __DATA __objc_selrefs "$bin" | grep -E '101038f68|101036838|101036308'
strings -t x "$bin" | grep -E 'eb7600|ec7770|ec9650'
```

El siguiente lector mínimo depende de los offsets de `__swift5_types` de esta compilación. Lee punteros relativos de 32 bits a descriptores de tipos y campos. Si cambia el SHA-256 hay que recalcular las secciones con `otool -l`.

```sh
python3 - "$bin" <<'PY'
from pathlib import Path
import hashlib, struct, sys
data = Path(sys.argv[1]).read_bytes()
assert hashlib.sha256(data).hexdigest() == "c6dfa0abf5501b8c53484a120be7c5f487249180c50e381c9316dc7205dcf172"
def relative(p):
    return p + struct.unpack_from("<i", data, p)[0]
def string(p):
    return data[p:p+160].split(b"\0")[0].decode(errors="replace")
for p in range(0xed5a64, 0xed5a64 + 0x2194, 4):
    descriptor = relative(p)
    if not 0 <= descriptor < len(data) - 32:
        continue
    fields = relative(descriptor + 16)
    if fields not in {0xe65520, 0xe6f0f4, 0xe6f4b0, 0xe6f618, 0xe6f6d4,
                      0xe6f78c, 0xe7b1e0, 0xe7b2b0, 0xe7c440}:
        continue
    _, stride, count = struct.unpack_from("<HHI", data, fields + 8)
    names = [string(relative(fields + 24 + n * stride)) for n in range(count)]
    print(hex(fields), string(relative(descriptor + 8)), names)
def word(p):
    return struct.unpack_from("<I", data, p)[0]
for slot in (0x1038f68, 0x1036838, 0x1036308):
    print(hex(slot), string(word(slot)))
# Seguir BL hasta el stub Objective-C. Decodificar ADRP y LDR de x1.
for call in (0x56f97c, 0x56f998, 0x56f9bc, 0x570480, 0x571494):
    stub = call + 4 * (word(call) & 0x3ffffff)
    adrp, ldr = word(stub), word(stub + 4)
    assert adrp & 0x9f00001f == 0x90000001
    page = ((adrp >> 5 & 0x7ffff) << 2) | (adrp >> 29 & 3)
    slot = (stub & ~4095) + (page << 12) + 8 * (ldr >> 10 & 4095)
    print(hex(call), string(word(slot)))
PY
```

El proveedor nativo de REA indicó que Hopper no estaba disponible y que Ghidra e IDA carecían de configuración. Se trabajó con metadatos y ensamblador, sin recuperar fuentes Swift originales, instalar software, ejecutar Skydive ni inspeccionar datos del usuario.
