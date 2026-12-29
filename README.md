# AtomicRender

Motor de renderizado y composición del **Atomic SDK**. Convierte las listas de comandos visuales que produce `AtomicCore` en contenido dibujado en cada plataforma.

## De qué se encarga
- **Dibujo:** formas, curvas, rellenos, trazos, degradados, texto e imágenes.
- **Composición y efectos:** transformaciones, clips anidados, opacidades, sombras y shaders.
- **Plataformas:** ejecutor nativo en **macOS** (CoreGraphics, CoreText y AppKit) y en **Windows** (Direct2D y DirectWrite).

## Dependencias
- **macOS:** ninguna dependencia de otros módulos Atomic.
- **Windows:** [AtomicGraphics](https://github.com/erhusoft/AtomicGraphics) y [AtomicText](https://github.com/erhusoft/AtomicText).
