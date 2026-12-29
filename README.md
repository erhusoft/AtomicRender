# AtomicRender

Motor de renderizado y composición del **Atomic SDK**. Convierte listas de comandos visuales (`Equatable` y `Sendable`) en contenido dibujado usando los servicios gráficos de cada plataforma, sin depender de `View`, `State` ni `GraphHost`.

## Estado actual

Paquete Swift independiente sin dependencias de otros paquetes Atomic.

- **Disponible (macOS):** ejecutor nativo (`NativeMacRenderer`) sobre CoreGraphics, CoreText, AppKit e ImageIO. Incluye curvas cuadráticas/cúbicas, rellenos y trazos, degradados lineales y radiales, texto, imágenes/símbolos, transformaciones afines, clips anidados, opacidad de grupo, sombras, shaders Metal (`RenderShader` / `ShaderRunner`) y renderizado a bitmap con escala configurable.
- **Integración:** `AtomicCore` convierte sus listas mediante `DisplayList.renderDisplayList()`. `AtomicUI` usa `NativeMacRenderer` en macOS (`#if os(macOS)`).
- **Pendiente:** ejecutores de Windows (Direct2D/DirectWrite) y Linux (Skia por evaluar), cachés entre fotogramas, máscaras de imagen generales y modos de mezcla adicionales.

## Flujo en el SDK

```text
AtomicUI → AtomicCore → comandos visuales → AtomicRender → CoreGraphics / CoreText
