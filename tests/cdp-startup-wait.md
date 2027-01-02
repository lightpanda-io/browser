# Explicit blank target startup wait

This is a regression-only change for #4994. The tests intentionally fail on
`d07bb50`. It does not implement startup waiting and is not ready to merge.

## Observed behavior

In Chrome 158, with browser-level `Target.setAutoAttach` enabled, a newly
created explicit `about:blank` target reports `waitingForDebugger: true`
when `waitForDebuggerOnStart` is true. Debugger setup and `Runtime.evaluate`
still work. The first `Page.navigate` receives no reply and makes no document
request until `Runtime.runIfWaitingForDebugger` resumes that target.
A `location.assign()` initiated through `Runtime.evaluate` is also held,
although the evaluation itself returns. With waiting disabled, both forms of
navigation proceed before resume.

These observations concern an explicit blank target. An initially nonblank
explicit target fetched its document and ran its first script in the same
Chrome comparison even with waiting enabled. The tests make no claim about
suspending all JavaScript or all target-creation paths.

## Run the regression

Use the repository's supported Zig toolchain and cached V8 libraries.

```sh
make download-v8
make test F="cdp.target: startup wait"
make fmt
```

The focused run passes 2 of 6 tests. The waiting-flag test fails with
`expected true, found false`. Each waiting-navigation test fails with
`expected 0, found 1` for `Network.requestWillBeSent`. The target-domain run
passes 37 of 41 tests, with the same four failures. Formatting passes.

The four true-path tests expose the missing waiting flag and the premature
navigation through three paths. The two false-path controls exercise the same
local document and must pass. The document's first script checks that the
script installed before navigation ran first.

The navigation tests do not stop at the reported waiting flag. They inspect
`Network.requestWillBeSent`, the navigation response, `Page.frameNavigated`,
and the current document URL before resume. A runner tick gives queued
JavaScript navigation a chance to start without a timing-dependent sleep.
After resume, they require one document request and the expected first-script
result. The fixture makes no external requests.

## Implementation decision still needed

`Page.navigate` uses `Frame.navigate` directly for an untouched blank target.
After evaluation, it uses `Session.initiateRootNavigation`. JavaScript
navigation enters `Session.processQueuedNavigation`, which the runner drains
before other work. `Target.setAutoAttach` currently discards the wait parameter,
and `Runtime.runIfWaitingForDebugger` only acknowledges the command.

A command-only queue would leave JavaScript navigation unblocked. A fix needs
one per-target navigation policy shared by these paths, with owned deferred
navigation data and defined behavior for replacement, cancellation, detach,
and close. It must leave other targets and debugger setup runnable. Those
ownership and scheduling decisions are outside this regression-only patch.
