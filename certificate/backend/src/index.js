// Certificate Service - AWS Lambda entry point (handler = src/index.handler).
// Runs the Express app in app.js inside Lambda, the same way as the other team services.
//
// On a cold start the secrets are loaded from Secrets Manager FIRST, and only then is the app
// imported: db.js creates its connection pool as soon as it is loaded and needs DATABASE_URL.
import serverless from 'serverless-http';
import { loadSecrets } from './secrets.js';

let run;

async function getRunner() {
  if (run) return run;
  await loadSecrets();
  const { default: app } = await import('./app.js');
  run = serverless(app, {
    binary: ['application/pdf'], // the certificate PDF goes back base64-encoded
    request(req, event) {
      // Caller's IP from API Gateway, used by the rate limiter
      req.sourceIp = event?.requestContext?.http?.sourceIp // HTTP API
        || event?.requestContext?.identity?.sourceIp; // REST API
      // Floci/REST paths can carry a stage prefix ("/prod/certificates/..."): keep only "/certificates/..."
      req.url = req.url.replace(/^.*?(?=\/certificates)/, '');
    },
  });
  return run;
}

export async function handler(event, context) {
  // Events in the HTTP API shape (rawPath + requestContext.http.method) that don't say
  // version "2.0" - e.g. ones built by hand for `aws lambda invoke` in the test script -
  // would otherwise be read as REST events with no path. Mark them so they route correctly.
  if (!event.httpMethod && event.rawPath && event.requestContext?.http?.method && !event.version) {
    event.version = '2.0';
    event.rawQueryString ??= '';
    event.headers ??= {};
  }
  let runner;
  try {
    runner = await getRunner();
  } catch {
    // Secrets could not be loaded: answer 503 (with CORS for the browser) instead of crashing
    const origin = event.headers?.origin || event.headers?.Origin || '';
    const allowed = (process.env.FRONTEND_ORIGIN || '').split(',').map((o) => o.trim()).includes(origin);
    return {
      statusCode: 503,
      headers: {
        'Content-Type': 'application/json',
        ...(allowed && { 'Access-Control-Allow-Origin': origin, Vary: 'Origin' }),
      },
      body: JSON.stringify({ error: 'The service is starting up or misconfigured. Please try again in a moment.' }),
    };
  }
  return runner(event, context);
}
