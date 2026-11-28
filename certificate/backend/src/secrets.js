// Loads the service's secrets from AWS Secrets Manager once per Lambda container (cold start).
//
// The secret "certificate-service/config" is a JSON object, e.g.
//   { "DATABASE_URL": "postgresql://certificate_service:...", "BREVO_API_KEY": "xkeysib-..." }
// Its values are copied into process.env, so the rest of the code reads them as before.
// - The secrets are no longer in the Lambda configuration (anyone allowed to read the function's
//   settings used to see the database password and the Brevo key in plain text).
// - IAM lets this function read this one secret only (infra/policy.json).
// - Secret values are never logged.
// Local runs (npm start) don't set SECRET_ID and keep using .env.

import { SecretsManagerClient, GetSecretValueCommand } from '@aws-sdk/client-secrets-manager';
import { awsClientOptions } from './aws.js';

let loaded = false;

export async function loadSecrets() {
  const secretId = process.env.SECRET_ID;
  if (loaded || !secretId) return;
  const client = new SecretsManagerClient(awsClientOptions());
  let values;
  try {
    const out = await client.send(new GetSecretValueCommand({ SecretId: secretId }), { abortSignal: AbortSignal.timeout(5000) });
    values = JSON.parse(out.SecretString);
  } catch (err) {
    console.log(JSON.stringify({ event: 'secrets_load_failed', secretId, reason: `${err.name}: ${err.message}`.slice(0, 200) }));
    throw new Error('Configuration could not be loaded'); // fail closed: no database without its credentials
  }
  for (const [key, value] of Object.entries(values)) {
    if (typeof value === 'string') process.env[key] = value;
  }
  loaded = true;
  console.log(JSON.stringify({ event: 'secrets_loaded', secretId, keys: Object.keys(values) })); // names only, never values
}
