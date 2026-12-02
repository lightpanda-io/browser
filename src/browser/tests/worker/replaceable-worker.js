// `console` and `origin` are replaceable on WorkerGlobalScope: assignment must
// replace the value even in strict mode, rather than throwing through the
// getter-only accessor. `self` is not [Replaceable] there (unlike Window.self):
// strict-mode assignment throws and the value is kept.
(function () {
  "use strict";
  const g = self;
  try {
    const results = {};

    const prevConsole = g.console;
    g.console = { marker: 7 };
    results.console_replaced = g.console.marker === 7;
    g.console = prevConsole;
    results.console_restored = g.console === prevConsole;

    try {
      g.self = "REPLACED";
      results.self_threw = false;
    } catch (e) {
      results.self_threw = e instanceof TypeError;
    }
    results.self_kept = g.self === g;

    results.origin = g.origin;
    g.origin = "REPLACED";
    results.origin_replaced = g.origin === "REPLACED";

    g.postMessage({ ok: true, results });
  } catch (e) {
    g.postMessage({ ok: false, err: String(e) });
  }
})();
