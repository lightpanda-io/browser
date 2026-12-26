// Timers around self.close(): none of them runs once it did.
const late = (name) => () => postMessage(name);

setTimeout(() => {
  const timeout = setTimeout(late('timeout'), 1);
  const interval = setInterval(late('interval'), 1);
  const frame = requestAnimationFrame(late('frame'));
  requestAnimationFrame(late('other frame'));
  postMessage('closing');
  self.close();

  // Those from before are gone, and still can be cleared
  clearTimeout(timeout);
  clearInterval(interval);
  cancelAnimationFrame(frame);

  // As many as it takes to reuse what the others left
  const ids = new Set();
  for (let i = 0; i < 100; i++) {
    ids.add(requestAnimationFrame(late('late frame')));
    ids.add(setTimeout(late('late timeout'), 0, i));
    ids.add(setInterval(late('late interval'), 1));
  }
  ids.forEach((id) => { clearTimeout(id); });
  requestAnimationFrame(late('last frame'));
  setTimeout(late('last timeout'), 0);
  postMessage('closed');
}, 0);
