// Load through the real path: localhost:28443 -> kind NodePort -> Envoy Gateway -> Service -> pods.
// Run with `make load` (steady) or `make rollout-test` (steady while the Deployment is replaced).
import http from 'k6/http';
import { check } from 'k6';

const RATE = Number(__ENV.RATE || 60);
const DURATION = __ENV.DURATION || '60s';

export const options = {
  hosts: { 'linkflare.test': '127.0.0.1' },
  insecureSkipTLSVerify: true, // the lab CA is private; `make smoke` verifies the chain with curl --cacert
  scenarios: {
    steady: {
      executor: 'constant-arrival-rate',
      rate: RATE, timeUnit: '1s', duration: DURATION,
      preAllocatedVUs: 20, maxVUs: 200,
    },
  },
  thresholds: {
    // Zero tolerance: not one failed request, and the tail stays reasonable.
    checks: ['rate==1'],
    http_req_failed: ['rate==0'],
    http_req_duration: ['p(99)<500'],
  },
};

const BASE = 'https://linkflare.test:28443';
const JSON_HEADERS = { headers: { 'Content-Type': 'application/json' } };

export function setup() {
  const codes = [];
  for (let i = 0; i < 20; i++) {
    const r = http.post(`${BASE}/api/links`, JSON.stringify({ url: `https://example.org/${i}` }), JSON_HEADERS);
    check(r, { 'seed created': (x) => x.status === 201 });
    codes.push(r.json('code'));
  }
  return { codes };
}

export default function (data) {
  if (Math.random() < 0.05) {
    const r = http.post(`${BASE}/api/links`, JSON.stringify({ url: 'https://example.org/new' }), JSON_HEADERS);
    check(r, { 'create 201': (x) => x.status === 201 });
  } else {
    const code = data.codes[Math.floor(Math.random() * data.codes.length)];
    const r = http.get(`${BASE}/${code}`, { redirects: 0 });
    check(r, { 'redirect 302': (x) => x.status === 302 });
  }
}
