# Regenerate the README and social images

- `sample-rendered.png` is the full-page CLI export of [the sample Markdown](../../examples/sample.md).
- `readme-comparison.png` pairs the source Markdown with the full export.
- `social-preview.png` pairs the sample's Mermaid fence with the flowchart cropped from the export.

From the repository root, run:

~~~sh
Scripts/readme-images/make-images.sh
~~~

Use macOS 26 or later, `marsdawn` 0.8.0 from Homebrew (or set `MARSDAWN` to the binary),
and the Xcode command-line tools for `swiftc`. You can invoke the script by its
path from any directory. Use `--out DIR` to write the three PNGs elsewhere.

The script checks that the CLI succeeds and reports one 600 px-wide PNG covering
every source line, with matching decoded dimensions and no warnings. The README
comparison fails if scaling the export to 472 px wide makes it taller than
450 px at 1x. The script also checks that the text fits and the social PNG is
under 1 MB. All checks pass before any output image is replaced.

For a non-English first preferred language, the script temporarily sets
`AppleLanguages` to `en-US` in the `marsdawn` preferences domain
so the export shows “Note”. The export's exit trap restores the old value or
removes the temporary key. The trap also removes an empty preferences plist
created for a previously absent domain. Global preferences are untouched.

The artwork uses the system UI font and Menlo. Pixel output can vary across
macOS or WebKit versions, so compare on the same machine.

Run `Scripts/readme-images/make-images.sh --check` to render into a temporary
directory and compare against `docs/images/`. This compares dimensions and
decoded sRGB RGBA pixels, reports the result per image, and exits nonzero if any
image differs. To compare a pair from two output directories, compile and run
the helper directly.

~~~sh
work=$(mktemp -d)
swiftc -O Scripts/readme-images/compose.swift -o "$work/compose"
"$work/compose" compare /path/to/first.png /path/to/second.png
rm -r "$work"
~~~

Upload `social-preview.png` by hand in the GitHub repository under
**Settings → General → Social preview**. The script only writes local files.

Last regenerated with: macOS 27.2.1 (build 26B131), marsdawn 0.8.0, Apple Swift 6.4.4 (swiftc), system first preferred language zh-Hant-TW (script set marsdawn AppleLanguages to en-US and restored it), 2026-12-19.
