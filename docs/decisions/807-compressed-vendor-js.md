# Compressed vendored JS resources (#807)

Decision: ship the four vendored JavaScript bundles in
`Sources/MarsDawnKit/Resources/Preview/vendor/` (`mermaid.min.js`, `katex.min.js`,
`highlight.min.js`, `js-yaml.umd.min.js`) LZFSE-compressed with a `.lzfse` suffix, and decompress
them on first read through `CompressedResourceStore` (`Sources/MarsDawnKit/CompressedResource.swift`)
using Foundation's `NSData.decompressed(using: .lzfse)`.

`CompressedResourceStore` caches decompressed bytes in memory for the life of the process behind an
`OSAllocatedUnfairLock`, re-checking the cache and decompressing under the lock so concurrent
requests for the same resource decompress it only once. Failures throw and are not cached. If an
uncompressed file exists at the requested URL, the store returns it directly without caching,
preserving the previous behaviour.

`PreviewSchemeHandler` reads files through `PreviewResourceCache` (mars-dawn#805), whose default
reader is `CompressedResourceStore.shared.data(for:)`, so a compressed file is also held in that
cache (the same `Data` buffer). The default reader no longer asks for `.mappedIfSafe`. Request
paths (`vendor/mermaid.min.js`, etc.), `Content-Type` (`text/javascript`), CSP, `index.html`,
`data.html`, `preview.js`, and `MarsDawnExport` stay unchanged.

## Algorithm choice

Measured across the four vendored JS files (6.04 MB total uncompressed) on an M-series Mac mini:

- **LZFSE (chosen):** ~1.73 MB compressed (~71% smaller), ~3 ms cold decompression total, built into
  Foundation on macOS and iOS with no new dependencies.
- **LZMA (rejected):** ~1.32 MB compressed (~410 KB smaller than LZFSE), but ~38 ms cold
  decompression — an order of magnitude slower on first preview load for a modest size gain.
- **zlib (rejected):** ~1.76 MB, ~28 ms.
- **Brotli (rejected):** Apple's encoder (a fixed low level) gave ~1.75 MB, ~9 ms.

The figures are for the decoding alone, on one machine; iOS devices and Intel Macs were not measured.

## Updating a vendored JS file

1. Put the new uncompressed `.js` file in `Sources/MarsDawnKit/Resources/Preview/vendor/`.
2. Update the matching `vendor/LICENSE-*.txt` record (version, upstream source, uncompressed
   SHA-256), `NOTICE`, and the pinned digest in `CompressedResourceTests`.
3. Run `swift Scripts/compress-preview-vendor.swift` from the repository root. It writes
   `<name>.lzfse`, round-trip verifies it, removes the uncompressed file, and prints the raw size,
   compressed size, and uncompressed SHA-256.
4. Run `swift Scripts/compress-preview-vendor.swift --check` and the test suite (`Vendored*Tests`,
   `CompressedResourceTests`, plus library-specific tests such as `DataDocumentJSYAMLProbeTests`
   or `MermaidCorpusTests`).

## Rollback

Run `swift Scripts/compress-preview-vendor.swift --restore` from the repository root to decompress
all four files back to their uncompressed names and remove the `.lzfse` files. Then remove what
requires the compressed form: `sourceTreeShipsOnlyCompressedFilesAndDecompressesToExpectedDigests`
and `builtBundleShipsOnlyCompressedFilesAndDecompressesToExpectedDigests` in
`CompressedResourceTests`, the `.lzfse` file name in `VendoredKatexTests.noContribExtensionIsVendored`,
and the `.lzfse` paths in `NOTICE`. No runtime code change is needed: `CompressedResourceStore`
already serves uncompressed files when present.

`--check` compares the committed bytes with what this machine's LZFSE encoder produces. It matched
on macOS 27.2; whether another macOS version encodes the same bytes has not been checked. The tests
pin the decompressed bytes only, so they don't depend on that.
