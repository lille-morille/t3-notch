# Screenshot selection

Run `swift test --filter extensionReference` on macOS. The test reads the saved PNGs and asks
`ScreenshotSelection` for a pick at each point. Only the image and its logical size go into
the picker. It never sees the page, the answer boxes or the extension.

The pages exercise fields, buttons, icons, links, rows and their enclosing panels.
The author specifies which elements count as controls and marks the visible parent with
`data-parent`. The generator uses the actual browser extension's `__t3n.hit` to check that
each point hits the intended control. It aborts on disagreement or occlusion. Keep the
pages static and local. Never commit screenshots from a signed-in browser.

- Test the center and right padding separately at 1200 × 800 (2x) and 390 × 844 (3x).
- Score the first pick, whether the box is reachable at any level, extra steps for
  reachable boxes, and whether the parent is present. A hit needs at least 0.70
  intersection over union in logical points. A missing result counts as a miss.
- These 88 probes cover 11 controls in three layouts. They share content across
  themes and viewports. They measure regressions, not accuracy on arbitrary apps.
  The inbox layout was added after tuning on settings and checkout.
- For native coverage, also replay `T3Notch --select-eval` on private recordings and
  `T3Notch --select-eval scripts/select-eval/*` on the public wrapped-link case.

To regenerate, provide Playwright on Node's module path and run
`node scripts/component-eval/capture.cjs`. Set `CHROMIUM` for a custom executable.
The driver launches a clean headless browser and closes it before exiting.
Font and browser changes can move the boxes. Review both the PNG and the JSON.
