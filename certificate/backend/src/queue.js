// Puts a ready-to-send email on the SQS queue "certificate-emails".
// The certificate-mailer Lambda takes it from there and sends it through Brevo; if sending fails
// SQS retries it, and after 3 failed attempts moves it to "certificate-emails-dlq".
// - The request never waits for Brevo, and a Brevo outage never affects users.
// - The queue is encrypted at rest and keeps messages 1 day at most (they hold an email address).
// - IAM lets this function sqs:SendMessage to this one queue only (infra/policy.json).

import { SQSClient, SendMessageCommand } from '@aws-sdk/client-sqs';
import { awsClientOptions } from './aws.js';

let client;

export async function enqueueEmail(email) {
  // On Floci the SDK must talk to FLOCI_ENDPOINT, not to the host name inside the queue URL
  if (!client) client = new SQSClient({ ...awsClientOptions(), useQueueUrlAsEndpoint: false });
  try {
    const out = await client.send(new SendMessageCommand({
      QueueUrl: process.env.EMAIL_QUEUE_URL,
      MessageBody: JSON.stringify(email),
      MessageAttributes: { kind: { DataType: 'String', StringValue: email.kind } },
    }), { abortSignal: AbortSignal.timeout(3000) });
    console.log(JSON.stringify({ event: 'email_queued', kind: email.kind, certificateId: email.certificateId, messageId: out.MessageId }));
    return true;
  } catch (err) {
    console.log(JSON.stringify({ event: 'email_queue_failed', kind: email.kind, certificateId: email.certificateId, reason: `${err.name}: ${err.message}`.slice(0, 200) }));
    return false;
  }
}
