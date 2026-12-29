# AtomicRender

Motor de renderizado y composición del **Atomic SDK**.

Su función es tomar las listas de comandos visuales que produce `AtomicCore` y convertirlas en contenido dibujado usando los servicios gráficos de cada plataforma, sin depender de `View`, `State` ni `GraphHost`.

## De qué se encarga
- **Dibujo:** formas, curvas, rellenos, trazos, degradados, texto e imágenes.
- **Composición:** transformaciones, clips anidados, opacidad de grupo y sombras.
- **Efectos y shaders:** ejecución de efectos visuales y shaders (`RenderShader`).
- **Plataformas:** ejecutor nativo activo en **macOS** (CoreGraphics, CoreText y Metal); **Windows** y **Linux** pendientes.
