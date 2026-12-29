# GlassBall

Floating liquid-glass ball tweak for jailbroken iOS 15–17.3.1 (rootless,
single package; RootHide can install rootless packages).

- Drag, fling and bounce with physics; edge snap and position memory
- Tap to ripple-expand a custom app launcher
- Long-press for settings (choose apps, toggles)
- Clock face, idle dim, haptics

Build: GitHub Actions on a macOS runner with Theos (see
`.github/workflows/build.yml`), or locally on macOS with Theos installed:
`make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless`
