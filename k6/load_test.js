import http from 'k6/http';
import { check, sleep } from 'k6';

// Base configuration
const BASE_URL = __ENV.BASE_URL || 'http://127.0.0.1:3005';

// Simple helpers
function randInt(max) { return Math.floor(Math.random() * max); }
function jsonHeaders(extra = {}) { return { headers: Object.assign({ 'Content-Type': 'application/json' }, extra) }; }

// One-off request functions (exported as exec entry points)
export function get_root() {
  const res = http.get(`${BASE_URL}/`, { tags: { endpoint: 'root', name: 'GET_/' }, responseType: 'none', maxRedirects: 0, redirects: 0, timeout: '10s' });
  check(res, {
    'root status 200': (r) => r.status === 200,
  });
  sleep(0.1);
}

export function post_user() {
  const userId = 1 + randInt(1_000_000);
  const body = JSON.stringify({
    name: `User-${userId}`,
    email: `user${userId}@example.com`,
    age: 20 + (userId % 40),
  });
  const res = http.post(`${BASE_URL}/api/users/${userId}`, body, { ...jsonHeaders(), tags: { endpoint: 'create_user', name: 'POST_/api/users/:userId' }, responseType: 'none', maxRedirects: 0, redirects: 0, timeout: '10s' });
  check(res, {
    'create user status 201': (r) => r.status === 201,
  });
  sleep(0.1);
}

export function get_jwt_verify() {
  // This endpoint expects a redirect_url and returns 302
  const redirectUrl = encodeURIComponent('https://example.com/return');
  const res = http.get(`${BASE_URL}/_hcms/mem/jwt/verify?redirect_url=${redirectUrl}`, { tags: { endpoint: 'jwt_verify', name: 'GET_/_hcms/mem/jwt/verify' }, responseType: 'none', maxRedirects: 0, redirects: 0, timeout: '10s' });
  check(res, {
    'jwt_verify status 302': (r) => r.status === 302,
  });
  sleep(0.1);
}

// k6 scenarios
export const options = {
  // Adjust preAllocatedVUs/maxVUs if your machine struggles
  scenarios: {
    // Ramp request rate against GET /
    root_ramp_rate: {
      executor: 'ramping-arrival-rate',
      exec: 'get_root',
      startRate: 20,
      timeUnit: '1s',
      preAllocatedVUs: 50,
      maxVUs: 500,
      stages: [
        { duration: '1m', target: 50 },
        { duration: '2m', target: 150 },
        { duration: '2m', target: 200 },
        { duration: '1m', target: 0 },
      ],
    },

    // Constant arrival rate against POST /api/users/:userId
    create_user_rate: {
      executor: 'constant-arrival-rate',
      exec: 'post_user',
      rate: 75,           // requests per timeUnit
      timeUnit: '1s',
      duration: '3m',
      preAllocatedVUs: 100,
      maxVUs: 500,
    },

    // Spike on the 302 redirect endpoint
    jwt_verify_spike: {
      executor: 'ramping-vus',
      exec: 'get_jwt_verify',
      startVUs: 1,
      stages: [
        { duration: '15s', target: 50 },
        { duration: '30s', target: 150 },
        { duration: '30s', target: 150 },
        { duration: '15s', target: 0 },
      ],
      gracefulRampDown: '5s',
    },
  },

  // Per-endpoint latency and error SLOs
  thresholds: {
    'http_req_failed': ['rate<0.02'],
    'http_req_duration{name:GET_/}': ['p(95)<200', 'p(99)<400'],
    'http_req_duration{name:POST_/api/users/:userId}': ['p(95)<300', 'p(99)<600'],
    'http_req_duration{name:GET_/_hcms/mem/jwt/verify}': ['p(95)<200', 'p(99)<400'],
  },
};

// Default function not used when scenarios specify execs, but kept for ad-hoc single-run usage
export default function () {
  get_root();
  post_user();
  get_jwt_verify();
}
