// certificate-mailer Lambda: consumer of the SQS queue "certificate-emails" (batch size 1).
// For each message it sends the email through Brevo. If Brevo fails it THROWS, so SQS makes the
// message visible again and retries it; after 3 failed attempts SQS moves it to the dead-letter
// queue "certificate-emails-dlq" (an alarm on the DLQ notifies certificate-alerts).
// Its role may only: read this queue, read its own secret (the Brevo key) and write its own logs.
// It has no database access.

import { loadSecrets } from './secrets.js';
import { sendBrevo } from './brevo.js';

export async function handler(event) {
  await loadSecrets(); // SECRET_ID = certificate-mailer/config -> BREVO_API_KEY
  for (const record of event.Records || []) {
    const email = JSON.parse(record.body);
    const attempt = Number(record.attributes?.ApproximateReceiveCount || 1);
    console.log(JSON.stringify({ event: 'email_attempt', kind: email.kind, certificateId: email.certificateId, attempt }));
    const sent = await sendBrevo(email);
    if (!sent) throw new Error(`Email not sent (attempt ${attempt}); SQS will retry`);
  }
  return { sent: (event.Records || []).length };
}
