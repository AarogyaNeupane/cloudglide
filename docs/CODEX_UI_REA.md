# Cursor, voz y panel flotante de Codex para Mac

Inspección estática del 14 de diciembre de 2026. Esta instalación se llama `/Applications/ChatGPT.app`, tiene identificador `com.openai.codex` y versión 26.1212.21740 (41015). Los archivos están en `Contents/Resources`. Las posiciones siguientes cuentan caracteres Unicode desde cero en cada módulo JavaScript decodificado en UTF-8.

## Comportamientos presentes en el código distribuido

- **Foco del editor.** En `app.asar`, módulo `.vite/build/early-bootstrap-916-9df7c52764eb9540.js` (en adelante, host), alrededor de 758257, `completeQuickChatFocus` compara el identificador de solicitud, la secuencia de visibilidad y la revisión del diseño. Exige una ventana lista con dimensiones calculadas. En 1856012, `showAndStart` del dictado comunica la sesión y contempla presentar el grabador con `showInactive`. Para Cloudglide conviene reservar el foco para escribir e invalidar solicitudes anteriores al cerrar.
- **Permisos.** El host (2774051 a 2780500) lee el estado del micrófono antes y después de pedirlo. Ofrece rutas distintas para abrir los ajustes de micrófono, captura y accesibilidad, además de revelar la aplicación en Finder. En 1846829 comprueba posibles conflictos del atajo predeterminado de Quick Chat en Mac. Esa rama trata Opción + Espacio. Hay que probar Control + Espacio y los permisos en el proceso firmado de Cloudglide.
- **Respuesta compacta.** En `webview.asar`, bajo `webview/assets/async/`, `869590.fa9d209f54.js` (42317 y 43915) excluye campos y controles de la zona de arrastre y contempla una vista previa de respuesta. En `914003.8ddcffb6a8.js` (39646 a 42931 y 47845) aparecen controles independientes para micrófono, silencio de salida y retorno a la voz, con geometría y opacidad según la presentación. Interesa conservar un resultado legible al plegar la interfaz.
- **Cursor en el panel.** El host (824477 a 825263) transforma una ubicación inactiva en un punto nulo. Antes de avisar a los observadores calcula la posición restando el origen de la ventana de contenido. En 823724 a 824365 aparecen rutas que alteran la zona de entrada y el paso de eventos. Esta capa permite evitar que una superposición tape el control de destino.
- **Movimiento en el navegador integrado.** El host (`moveMouse`, 2301650 aprox.) exige coordenadas finitas, asigna una secuencia y puede esperar a que llegue el cursor. El módulo `19674.a8b1aa1ad2.js` (6530 a 9540) usa animación por fotogramas, desplazamiento corto orientado y recorrido Bézier con muelle para distancias mayores. Permite saltar la animación y aplica escala y desplazamiento al punto. En 42348 a 43203, la capa ignora eventos de puntero y llama a `cursorArrived` con conversación y secuencia. El host valida el propietario (2365067) y limita la espera con un temporizador (2310040). La llegada del dibujo por sí sola no demuestra que una acción surtiera efecto.

## Evidencia y límites

REA, `analyze-javascript-application` de los tres módulos del visor extraídos a un directorio temporal. Evidencia `ev_1f008a18a1f0097b429e3e5f8dbc13a76511d9cd5fabdb055e1934196de7225d`. Se procesaron los tres archivos (224 966 bytes, 75 256 nodos de sintaxis, cero errores de análisis). La cobertura completa corresponde solo a esa selección. Los detalles anteriores se comprobaron leyendo directamente los métodos y sus llamadas en los módulos distribuidos, incluidos los del host.

| Archivo | SHA-256 |
| --- | --- |
| app.asar | `51a569e4bc9be31730acab40f443b1898481d5dce136a3897176fe953a738773` |
| webview.asar | `1e1290b835735baed2759f63a8c9deaacf1d25755ce2c1a8babe89abecec3917` |
| Host | `d9ea4f52fc953072b8a5c9e23775fe3da48513d19aa33b2bef1522ee7a89feaf` |

El primer análisis de `app.asar` con REA señaló una discrepancia de integridad en el componente externo `permissions.node` de Work Louder. El segundo intento con registro de discrepancias agotó el límite de 300 segundos del cliente MCP. Al comparar directamente los SHA-256 con el índice ASAR encontré siete discrepancias entre archivos externos. No deduje su causa ni usé esos binarios como prueba del flujo de permisos. Cada uno de los cuatro módulos JavaScript citados sí coincidió con su hash declarado.

Las rutas dinámicas pueden quedar sin resolver. Esta lectura del código empaquetado no comprueba qué funciones están activadas en una cuenta, tiempos de ejecución ni el funcionamiento privado del cursor nativo de Skydive. La evidencia del cursor animado corresponde al navegador integrado de Codex.
