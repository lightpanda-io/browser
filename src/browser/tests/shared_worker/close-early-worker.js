// Calling self.close() during initial script evaluation must drop pending connects.
onconnect = (event) => {
  event.ports[0].postMessage('unexpected-connect');
};
self.close();
