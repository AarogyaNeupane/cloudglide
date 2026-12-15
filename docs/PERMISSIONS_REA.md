# Qué significa controlar el Mac sin repetir autorizaciones

Revisión local del 14 de diciembre de 2026. El objetivo de producto es ejecutar en una sesión las tareas cotidianas y dejar que el usuario interrumpa hablando o tomando el control. Hay tres decisiones distintas.

1. macOS concede acceso al micrófono, a la captura de pantalla y a Accesibilidad. Cambiar el requisito de firma entre versiones puede invalidar las autorizaciones.
2. La persona decide si el proveedor seleccionado puede recibir una imagen y contexto de su escritorio. Abrir una app y manejar un control local no requieren entregar una imagen al modelo.
3. Ciertas acciones tienen consecuencias que justifican una revisión, por ejemplo enviar un mensaje o borrar datos.

## Evidencia del cliente

En este Mac, ChatGPT.app lleva el identificador com.openai.codex y la versión 26.1212.21740. Dentro del paquete hay dos ejecutables distintos que interesan aquí. La copia de Skydive incluida y la que figura en ~/.codex/skydive tienen el mismo SHA-256. REA se ejecutó con el CLI local después de que el transporte MCP se cerrara. No se modificó el registro de herramientas.

| Binario ARM64 | SHA-256 | Evidencia REA inspect-macho |
| --- | --- | --- |
| Skydive | `c6dfa0abf5501b8c53484a120be7c5f487249180c50e381c9316dc7205dcf172` | `ev_d6d50ab4687ba950c797ab39ed5762a8ceb99db61335634014fe7d4d1f0206b6` |
| SkyComputerUseService de Codex | `47d0768721f52efdd65ea0d701de5dbe38240cb55e18d7d254a65b42da57b229` | `ev_311ebe380ad748899e77890a6ed516ec5346820356fb9ebe69ea2784db152de8` |

Los IDs vinculan el análisis a cada ejecutable. Los siguientes datos proceden de contrastar las importaciones con otool y las cadenas con strings. Las direcciones virtuales son previas a ASLR y las posiciones de texto son desplazamientos de archivo.

- Skydive importa AXIsProcessTrusted y AXIsProcessTrustedWithOptions en 0x100d49a50 y 0x100d49a5c, CGPreflightPostEventAccess y CGPreflightScreenCaptureAccess en 0x100d4a3e0 y 0x100d4a3ec. En 0xea75a0, 0xea7610 y 0xea7640 aparecen indicaciones de acceso al micrófono, a la pantalla y a Accesibilidad.
- También importa AXUIElementCopyElementAtPosition, AXUIElementPerformAction y CGEventPost, CGEventPostToPid. Es evidencia de las interfaces disponibles. La tabla de importaciones por sí sola no demuestra cuál se elige para un botón, ni que exista una automatización dedicada a Spotify.
- Se observan los nombres UserInputInterruption (0xd6a7a0), onPhysicalPointer (0xe90680), tapGeneration (0xe90702), quietPeriods (0xe90725) y pointerInterrupted (0xe907c0). En 0xeb0d70 y 0xeb0dc1 se describen interrupciones al redirigir en el lanzador o intervenir físicamente. Los contadores en 0xd9129f y 0xd912ba distinguen Escape de la redirección. No permiten deducir tiempos exactos.
- offersApproval en 0xe888ba, isGuardianApproval en 0xe8f310 y la ayuda de envío de aprobación en 0xea6f50 evidencian que el producto contempla revisiones. No conocemos su política de decisión completa.
- El servicio de Codex incluye un mensaje específico de Accesibilidad y Grabación de pantalla pendientes en 0xe20970 y el identificador Privacy_Accessibility en 0xe2ea70. El [análisis del host](CODEX_UI_REA.md) describe comprobaciones de micrófono y enlaces de ajustes. La investigación previa en codex-internals estudió otra versión de Computer Use.

La [publicación de OpenAI](https://openai.com/index/meet-skydive/) describe vídeo y voz continuos, prioridad de las entradas humanas y revisión previa para determinadas acciones. La inspección estática no permite reconstruir la inferencia remota, los criterios de aprobación ni el coste por acción. Tampoco demuestra que la suscripción exponga ese servicio a aplicaciones externas.

## Repetir sin abrir las apps

```sh
r="/Applications/ChatGPT.app/Contents/Resources"
s="$r/Skydive.app/Contents/MacOS/Skydive"
c="$r/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app/Contents/MacOS/SkyComputerUseService"
shasum -a 256 "$s" "$HOME/.codex/skydive/Skydive.app/Contents/MacOS/Skydive" "$c"
rea-agents inspect-macho "$s" --format json --full-output
rea-agents inspect-macho "$c" --format json --full-output
otool -Iv "$s" | grep -E 'AXIsProcessTrusted|CGPreflight|CGEventPost|AXUIElementPerformAction|AXUIElementCopyElementAtPosition'
strings -t x "$s" | grep -Ei 'interruption|quietPeriods|approval|allow accessibility|allow screen recording|allow microphone|tapGeneration'
strings -t x "$c" | grep -Ei 'permissions are still pending|Privacy_Accessibility'
```

## Consecuencias para Cloudglide

Usamos una identidad estable de firma, una cápsula que no debe tomar el foco al hablar, acciones locales verificadas contra la app activa y planificación visual para objetivos abiertos. El cursor solo informa de la intención de actuar. Antes de pulsar hay que volver a comprobar el objetivo. Tras el clic hay que observar el resultado. Si el usuario corrige la instrucción, la tarea anterior pierde la autoridad para emitir entradas. Véanse también [cursor y anotaciones](CURSOR_REA.md) y [memoria](SKYDIVE_REA_FINDINGS.md).
