// Publishes certificate events to the SNS topic "certificate-events" (issued / revoked).
// Anyone interested subscribes to the topic; this service does not need to know who listens.
//
// - Messages hold IDs only (no names, emails or revoke reasons): subscribers that need more
//   must call the API with their own permissions.
// - Publishing never blocks or undoes the action: a failure is logged and the request goes on.
// - IAM allows this function sns:Publish on this one topic only (infra/policy.json).

import { SNSClient, PublishCommand } from '@aws-sdk/client-sns';

let client;
function sns() {
  if (!client) {
    const endpoint = process.env.SNS_ENDPOINT; // set only on Floci (http://host.docker.internal:4566)
    client = new SNSClient({
      region: process.env.AWS_REGION || 'us-east-1',
      ...(endpoint && {
        endpoint,
        credentials: {
          accessKeyId: process.env.AWS_ACCESS_KEY_ID || 'test',
          secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY || 'test',
          sessionToken: process.env.AWS_SESSION_TOKEN,
        },
      }),
    });
  }
  return client;
}

// type: "CertificateIssued" | "CertificateRevoked"; data: { certificateId, workshopId }
export async function publishEvent(type, data) {
  const topicArn = process.env.SNS_TOPIC_ARN;
  if (!topicArn) {
    console.log(JSON.stringify({ event: 'event_publish_skipped', type, reason: 'SNS_TOPIC_ARN not set' }));
    return false;
  }
  try {
    const out = await sns().send(new PublishCommand({
      TopicArn: topicArn,
      Subject: type,
      Message: JSON.stringify({ type, ...data, at: new Date().toISOString() }),
      MessageAttributes: { eventType: { DataType: 'String', StringValue: type } }, // lets subscribers filter
    }), { abortSignal: AbortSignal.timeout(3000) });
    console.log(JSON.stringify({ event: 'event_published', type, certificateId: data.certificateId, messageId: out.MessageId }));
    return true;
  } catch (err) {
    console.log(JSON.stringify({ event: 'event_publish_failed', type, certificateId: data.certificateId, reason: `${err.name}: ${err.message}`.slice(0, 200) }));
    return false;
  }
}
