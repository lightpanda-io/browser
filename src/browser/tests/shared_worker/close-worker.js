// Timers and incoming port messages around self.close(): same-turn outgoing
// postMessage still delivers, but timers and subsequent incoming messages never run.
onconnect = (event) => {
  const port = event.ports[0];
  const late = (name) => () => port.postMessage(name);

  port.onmessage = (e) => {
    port.postMessage('echo:' + e.data);
  };

  setTimeout(late('timeout'), 1);
  setInterval(late('interval'), 1);
  port.postMessage('closing');
  self.close();
  setTimeout(late('last timeout'), 0);
  port.postMessage('closed');
};
