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

One `ExportPage` (web view, scheme handlers, message handler) is parked after a PDF or print job
that saved straight to a file. The reset between documents is a fresh navigation, made right after
the export: a new DOM and JavaScript realm, and the document's folder forgotten. Everything else an
export holds lives on a new `DocumentExporter`. A failed or cancelled export, a print-panel or
printer job, and a change of the remote-image setting never reuse a page.

Fallback: `UserDefaults` `reusesExportPage` = `false` builds a fresh page for every export.

Cost: a process that has exported keeps one idle web content process until it quits. The
`marsdawn` CLI exports once per process, so reuse does not change its time.

## Rejected

Clearing the DOM and `preview.js`'s module state in place: it saves one template load and leaves
every new piece of page state one forgotten line away from leaking into the next document.
