const express = require('express')
const app = express()
let requestCount = 0

app.use((req, res, next) => { requestCount++; next() })

app.get('/', (req, res) => res.json({
  message: 'Hello from K8s lab!',
  pod: process.env.POD_NAME || 'unknown',
  node: process.env.NODE_NAME || 'unknown'
}))

app.get('/health', (req, res) => res.json({ status: 'ok' }))

app.get('/metrics', (req, res) => {
  res.set('Content-Type', 'text/plain')
  res.send(`# HELP http_requests_total Total requests
# TYPE http_requests_total counter
http_requests_total ${requestCount}
`)
})

app.listen(3000, () => console.log('Listening on :3000'))
