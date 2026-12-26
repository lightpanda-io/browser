// Timers around self.close(): none of them runs once it did.
onconnect = (event) => {
  const port = event.ports[0];
  const late = (name) => () => port.postMessage(name);

  setTimeout(late('timeout'), 1);
  setInterval(late('interval'), 1);
  port.postMessage('closing');
  self.close();
  setTimeout(late('last timeout'), 0);
  port.postMessage('closed');
};
