# Export readiness and page reuse (mars-dawn#809, step 1)

## Readiness

The export page tells the exporter it is ready through a script message handler (`exportReady`),
registered on export pages only, so the app's preview gets no new bridge. Nothing polls: the
page rechecks when something that can change the answer happens (diagram and math classes,
images, fonts). The 20 s deadline is the safety net, and page errors are reported at once.

The watcher runs as a `callAsyncJavaScript` call that stays pending until it has posted. Its
result is not the signal. It is pending because WebKit throttles a windowless page that has no
call outstanding: with the watcher installed by a call that returned at once, a document with 102
diagrams went from about 2 s to more than the 20 s deadline (`CostCapExportTests`).

## Page reuse

A page that has run an export is never used again. After a PDF or print job that saved straight
to a file finishes, the pool starts a background task that creates at most one brand-new
`ExportPage` (web view, scheme handlers, message handler) and warms it up by loading the template,
so the next export takes a ready spare instead of waiting for a new WebContent process. Because
the spare is built inside the task after the export returns, the `marsdawn` CLI does not pay for
it before exiting. Everything else an export holds lives on a new `DocumentExporter`. A failed or
cancelled export, a print-panel or printer job, and a change of the remote-image setting never
prepare or take a mismatched spare.

A spare keeps less of the gain than reusing the page did. On an M4 Pro Mac mini, warm exports of a
small document with a diagram took 0.25 s (reused page 0.11 s, no spare 0.31 s); plain text 0.044 s
(0.036 s, 0.123 s); 87 pages 3.74 s (3.49 s, 3.78 s).

Fallback: `UserDefaults` `reusesExportPage` = `false` builds every page on demand.

Cost: a process that has exported keeps one idle web content process until it quits. The
`marsdawn` CLI exports once per process, so pre-warming a spare does not change its time.

## Rejected

- Clearing the DOM and `preview.js`'s module state in place: it saves one template load and leaves
  every new piece of page state one forgotten line away from leaking into the next document.
- Re-navigating and reusing a web view that already ran a print job: tried and rejected. On
  macos-26 CI the next export measured its layout at about zero width (so heading keep-with-next
  checks failed and the PDF differed). The exact WebKit cause is not confirmed.
