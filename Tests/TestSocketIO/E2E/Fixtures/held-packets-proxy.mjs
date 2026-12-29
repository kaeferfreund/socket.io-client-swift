import net from 'node:net';

// Passes a connection on to the port in UPSTREAM_PORT, but holds what the client
// sends for 150 ms and then delivers it in one piece. Networks do the same: the
// system keeps a small packet back until earlier ones are confirmed.
const upstreamPort = Number(process.env.UPSTREAM_PORT);
const sockets = new Set();

const server = net.createServer((client) => {
  const upstream = net.connect(upstreamPort, '127.0.0.1');
  let held = [];
  client.on('data', (chunk) => {
    held.push(chunk);
    if (held.length > 1) return;
    setTimeout(() => {
      if (!upstream.destroyed) upstream.write(Buffer.concat(held));
      held = [];
    }, 150);
  });
  upstream.on('data', (chunk) => client.write(chunk));
  for (const [socket, other] of [[client, upstream], [upstream, client]]) {
    sockets.add(socket);
    socket.on('error', () => {});
    socket.on('close', () => { sockets.delete(socket); other.destroy(); });
  }
});

server.listen(0, '127.0.0.1', () => {
  console.log(`READY port=${server.address().port} secret=0123456789abcdef`);
});
process.on('SIGTERM', () => {
  for (const socket of sockets) socket.destroy();
  server.close();
  setTimeout(() => process.exit(0), 50);
});
