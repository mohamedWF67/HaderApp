// certificate-notifier Lambda: the subscriber of both SNS topics.
//   certificate-events  -> CertificateIssued / CertificateRevoked from the Certificate Service
//   certificate-alerts  -> CloudWatch alarms changing state (access denied, flood, crashes ...)
// It writes every notification to its own CloudWatch log group as an audit trail.
// It has no database access and no secrets (its role may only write its own logs).

export async function handler(event) {
  for (const record of event.Records || []) {
    const sns = record.Sns || {};
    let message;
    try {
      message = JSON.parse(sns.Message);
    } catch {
      message = { text: String(sns.Message || '').slice(0, 500) };
    }
    const topic = (sns.TopicArn || '').split(':').pop();
    if (topic === 'certificate-alerts') {
      console.log(JSON.stringify({
        event: 'alarm_notification',
        alarm: message.AlarmName,
        state: message.NewStateValue,
        reason: message.NewStateReason,
      }));
    } else {
      console.log(JSON.stringify({ event: 'certificate_event_received', topic, subject: sns.Subject, message }));
    }
  }
  return { received: (event.Records || []).length };
}
