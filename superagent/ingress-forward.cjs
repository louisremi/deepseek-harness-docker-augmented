// Ingress for compose.superagent-egress.yaml: a plain TCP forwarder from this
// container's :3080 to deepseek-harness:3080.
//
// Docker publishes no port for a container whose only network is
// `internal: true`, so deepseek-harness cannot publish its own. This service
// sits on that internal network and on an ordinary one, publishes the port,
// and relays bytes unchanged (HTTP, WebSocket, the Host and Origin headers dsh
// fences on). It only ever connects to the one fixed target, so it gives the
// Harness no way out.
'use strict'
const net = require('node:net')

const [target = 'deepseek-harness', port = '3080'] = process.argv.slice(2)

const server = net.createServer((client) => {
  const upstream = net.connect(Number(port), target)
  const close = () => { client.destroy(); upstream.destroy() }
  client.on('error', close)
  upstream.on('error', close)
  client.pipe(upstream).pipe(client)
})
server.listen(Number(port), '0.0.0.0')

// PID 1 ignores SIGTERM unless it handles it: stop promptly on `compose down`.
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => process.exit(0))
