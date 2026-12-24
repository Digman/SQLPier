# SQLPier app icon and vector marks

The [production master](../design-system/art/SQLPier.png) is a 1254 × 1254 square with full-bleed artwork. Keep the navy background at the edges. The white database, turquoise wave and amber light should remain distinct at small sizes.

The [early study](../design-system/art/AppIcon.png) is retained as design material. The build reads only the production master for the application icon.

## Packaging and review

1. [Build the app](PACKAGING.md). The build uses `sips` to render 16, 32, 128, 256 and 512 pt images at 1× and 2×. `iconutil` packages them as `AppIcon.icns`.
2. Check the icon at small and large sizes. Verify the edge treatment and contrast in both appearances.
3. Use the [welcome mark](../design-system/logo/icon-light.svg) for the start page and the [monochrome mark](../design-system/logo/icon-ink.svg) for the menu bar. Each has its own geometry.

See the [brand guide](../design-system/Brand.html) for color and type examples.
