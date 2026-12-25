# AtomicRender

Motor de renderizado y composición del ecosistema Atomic. Su responsabilidad es convertir comandos visuales en contenido dibujado, utilizando los servicios gráficos de cada plataforma.

AtomicRender cubrirá dentro de Atomic el papel de una capa como RenderBox: reproducción de listas de dibujo, composición de capas, efectos y administración de recursos de renderizado, con una API propia.

## Estado actual

Primer entregable implementado como paquete Swift independiente, sin dependencias de otros paquetes Atomic. El contrato visual contiene únicamente valores `Equatable` y `Sendable`; el ejecutor de macOS utiliza CoreGraphics, CoreText, AppKit e ImageIO nativos.

Disponible: curvas cuadráticas y cúbicas reales, rellenos y trazos, degradados lineales y radiales con todas sus paradas, texto con fuente/estilo/alineación, imágenes codificadas o referenciadas, transformaciones afines, clips anidados, opacidad de grupo, sombras y renderizado a bitmap con escala configurable. Los colores del contrato se expresan en sRGB sin premultiplicar.

AtomicCore convierte sus listas ya evaluadas mediante `DisplayList.renderDisplayList()`. AtomicUI utiliza este ejecutor en el hosting de macOS. Los callbacks de eventos, lifecycle y los ámbitos de animación permanecen en AtomicCore.

Pendiente: ejecutores Windows/Linux, cachés entre fotogramas, máscaras de imagen generales, modos de mezcla adicionales y gestión avanzada de GPU. La ruta Windows existente de AtomicUI conserva su backend anterior.

## Compilación y pruebas

```sh
swift build
swift test
```

En una Mac cuyo selector activo sea Command Line Tools, ejecutar con la toolchain completa de Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
```

La escena de prueba comprueba píxeles de curvas, texto, una imagen de dos colores, un degradado de tres paradas y clips anidados, a escalas 1 y 2. Para guardar su vista previa:

```sh
ATOMIC_RENDER_SCENE_PATH=/tmp/atomic-render-scene.png swift test
```

`NativeMacRenderer.render(_:in:)` espera un contexto cuyo CTM ya esté configurado con origen superior izquierdo y eje y hacia abajo. `image(_:width:height:scale:)` prepara ese contexto automáticamente. El ejecutor preserva el estado gráfico del contexto, rechaza ámbitos mal balanceados y comunica errores de recursos o degradados. Una imagen que no se encuentra deja su hueco: se dibuja el resto y al final se lanza `imageUnavailable`. Las imágenes y los símbolos se rasterizan a la escala del contexto.

Las imágenes admiten datos codificados, URL de archivo, nombre con ruta de bundle y símbolos del sistema. Un resolver opcional permite proporcionar recursos sin introducir dependencias de vistas o ventanas. CoreText compone el texto desde el rectángulo recibido, sin recortarlo (un rectángulo de menos de 1,5 veces el tamaño de fuente es una sola línea); los glifos posicionados externamente y el texto enriquecido quedan para una ampliación posterior.

## Responsabilidades

- **Contrato de dibujo:** definir comandos visuales independientes del árbol de vistas, con geometría, estilos, recursos y estado suficientes para reproducir una escena.
- **Ejecución de listas:** reproducir comandos de formas, imágenes y texto, con transformaciones, clips y una pila de estado.
- **Composición:** administrar capas y superficies fuera de pantalla, máscaras, opacidad de grupo y modos de mezcla.
- **Efectos:** ejecutar sombras, desenfoques y filtros de color, umbrales de opacidad y shaders de la app (`RenderShader`, funciones `[[ stitchable ]]` de Metal; en macOS las ejecuta `ShaderRunner`).
- **Recursos:** gestionar superficies, texturas y cachés, su reutilización y su ciclo de vida.
- **Fotogramas:** dibujar el estado visual recibido y coordinar su entrega a la superficie de presentación proporcionada por la integración de plataforma.
- **Diagnóstico:** permitir renderizado fuera de pantalla, capturas y métricas para comprobar resultados y rendimiento.

## Relación con los demás repositorios

| Repositorio | Responsabilidad y relación con AtomicRender |
| --- | --- |
| [AtomicCore](../AtomicCore/) | Construye las vistas, resuelve layout y calcula las propiedades animadas. Convierte el resultado presentado a comandos de AtomicRender. |
| [AtomicGraphics](../AtomicGraphics/) | Aporta primitivas y adaptadores gráficos para la integración futura de otros backends. El ejecutor macOS actual utiliza directamente los frameworks nativos y no depende de este paquete. |
| [AtomicText](../AtomicText/) | Resuelve fuentes, métricas y composición de texto. La integración de renderizado debe consumir resultados de texto coherentes con los utilizados para medirlo. |
| [AtomicKit](../AtomicKit/) | Atiende ventanas, eventos, escala y ciclo de vida de la plataforma. Proporciona la integración con la superficie de presentación. |
| [AtomicUI](../AtomicUI/) | Expone controles, escenas y APIs de aplicación sobre AtomicCore y la integración de plataforma. |
| [AtomicGraph](../AtomicGraph/) | Mantiene las dependencias reactivas del estado. AtomicRender recibe resultados visuales sin administrar el grafo reactivo. |

El flujo implementado en macOS es:

```text
AtomicUI → AtomicCore → comandos visuales → AtomicRender → CoreGraphics / CoreText
    ↕
AppKit: ventana y contexto de dibujo nativos
```

AtomicRender define el contrato de comandos que consume. AtomicCore los produce sin que AtomicRender dependa de `View`, `State`, `GraphHost` ni de tipos internos de AtomicCore. Esto evita una dependencia circular entre ambos paquetes.

La resolución de layout, la evaluación de `body` y el seguimiento de dependencias permanecen en AtomicCore y AtomicGraph. `DisplayListAnimator` permanecerá inicialmente en AtomicCore: calcula el estado visual de cada instante y AtomicRender lo dibuja.

## Backends por plataforma

| Plataforma | Integración prevista |
| --- | --- |
| **macOS** | CoreGraphics y CoreText nativos, con AppKit para la integración de ventanas. Metal podrá incorporarse si hacen falta capacidades GPU adicionales. |
| **Windows** | Adaptadores de AtomicGraphics y AtomicText sobre Direct2D y DirectWrite, con D3D11/DXGI para recursos GPU y presentación según las necesidades del backend. |
| **Linux** | Backend por definir. Skia es un candidato a evaluar para dibujo y composición; también se deberá resolver su integración con AtomicText y las superficies de AtomicKit. |

Los imports y las implementaciones se seleccionarán por plataforma. En macOS se utilizarán AppKit, CoreGraphics y CoreText del sistema. Las implementaciones de Windows y Linux se mantendrán separadas para evitar conflictos de nombres y dependencias.

La separación actual es explícita:

- `RenderGeometry.swift` y `RenderDisplayList.swift` contienen el contrato compartido y no importan frameworks gráficos de plataforma. Una fuente sin nombre selecciona la fuente del sistema en el backend, sin fijar un nombre de Apple en el contrato.
- `NativeMacRenderer.swift` está protegido íntegramente por `#if os(macOS)`, incluidos sus imports nativos.
- La conversión de AtomicCore permanece compartida: transforma datos y no instancia ejecutores ni importa AppKit, CoreGraphics o CoreText.
- El hosting de AtomicUI selecciona `NativeMacRenderer` con `#if os(macOS)`. La rama `#elseif os(Windows)` conserva exclusivamente el dibujado anterior; el ejecutor de AtomicRender para Windows sigue pendiente.
- Linux no selecciona ninguna de esas rutas ni dispone todavía de hosting nativo. Las APIs de presentación de ventanas están limitadas a macOS y la ruta anterior de Windows.
- La dependencia de target de AtomicUI hacia AtomicKit se activa solo para Windows; macOS utiliza AppKit del sistema.

Las pruebas de ejecución nativa solo se compilan en macOS. Esta separación no implica que se hayan compilado o validado AtomicCore y AtomicUI completos en Windows o Linux.

El contrato y el ejecutor macOS están implementados en Swift. Los adaptadores C/C++ futuros podrán exponer una interfaz C cuando resulte útil.

## Orden inicial de implementación

1. Definir comandos tipados y un contrato de backend; representar rutas, imágenes, texto y degradados con toda la información necesaria para dibujarlos.
2. Conectar AtomicCore con un renderer básico: formas, texto, imágenes, transformaciones y clips.
3. Añadir composición de capas, opacidad de grupo, máscaras, mezclas, sombras y filtros.
4. Integrar los fotogramas animados, la reutilización de recursos y la presentación por plataforma.
5. Incorporar shaders y efectos avanzados según las necesidades de AtomicUI (en macOS, hecho).

Las implementaciones deberán validarse de extremo a extremo, desde los comandos hasta los píxeles. Se comprobarán especialmente capas anidadas, elementos solapados, clips, sombras, escalas de pantalla y animaciones interrumpidas.

## Alcance de compatibilidad

AtomicRender tendrá una API propia para las necesidades de Atomic. No requiere reproducir los nombres, las clases ni la ABI privada de RenderBox, ni cargar ese framework para ejecutar sus backends.
