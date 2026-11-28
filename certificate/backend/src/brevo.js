// Sends one email through the Brevo API. Used by the certificate-mailer Lambda (the queue consumer),
// and directly by the service only when no queue is configured (local runs with npm start).
// The API key is never logged. Returns true when Brevo accepted the email.

export async function sendBrevo({ kind, certificateId, to, subject, text }) {
  if (!process.env.BREVO_API_KEY) {
    console.log(JSON.stringify({ event: 'email_failed', kind, certificateId, reason: 'BREVO_API_KEY not set' }));
    return false;
  }
  try {
    const res = await fetch('https://api.brevo.com/v3/smtp/email', {
      method: 'POST',
      headers: { 'api-key': process.env.BREVO_API_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        sender: { email: process.env.BREVO_SENDER_EMAIL, name: 'Workshop Certificates' },
        to: [{ email: to.email, name: to.name }],
        subject,
        textContent: text,
      }),
      signal: AbortSignal.timeout(8000),
    });
    if (res.ok) {
      console.log(JSON.stringify({ event: 'email_sent', kind, certificateId }));
      return true;
    }
    // Brevo explains failures in its JSON body (code + message).
    const body = await res.json().catch(() => ({}));
    console.log(JSON.stringify({ event: 'email_failed', kind, certificateId, status: res.status, code: body.code, message: body.message }));
    return false;
  } catch (err) {
    console.log(JSON.stringify({ event: 'email_failed', kind, certificateId, reason: err.name === 'TimeoutError' ? 'timeout' : err.message }));
    return false;
  }
}
