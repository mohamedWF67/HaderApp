// certificate-backup Lambda: keeps the DynamoDB table "certificates-replica" in step with Supabase.
//   - EventBridge Scheduler (every 15 min): full sync - writes every certificate and removes
//     replica entries whose certificate no longer exists.
//   - SNS "certificate-events" (CertificateIssued / CertificateRevoked): copies that one
//     certificate at once, so a revoke reaches the replica within seconds, not 15 minutes.
// Its role may only: read the service's database secret, write this one table, write its own logs.

import { loadSecrets } from './secrets.js';

export async function handler(event) {
  const started = Date.now();
  try {
    await loadSecrets(); // SECRET_ID = certificate-service/config -> DATABASE_URL
    const db = await import('./db.js'); // after the secret: the pool needs DATABASE_URL
    const replica = await import('./replica.js');
    const syncedAt = new Date().toISOString();

    const snsRecords = (event.Records || []).filter((r) => r.Sns);
    if (snsRecords.length) {
      for (const record of snsRecords) {
        const msg = JSON.parse(record.Sns.Message);
        const cert = msg.certificateId && (await db.findById(msg.certificateId));
        if (cert) await replica.putItems([replica.toItem(cert, syncedAt)]);
        console.log(JSON.stringify({ event: 'replica_updated', trigger: msg.type, certificateId: msg.certificateId, found: Boolean(cert) }));
      }
      return { updated: snsRecords.length };
    }

    const rows = await db.listAllCertificates();
    await replica.putItems(rows.map((c) => replica.toItem(c, syncedAt)));
    const live = new Set(rows.map((c) => c.verification_code));
    const stale = (await replica.listCodes()).filter((code) => !live.has(code));
    if (stale.length) await replica.deleteCodes(stale);
    console.log(JSON.stringify({ event: 'backup_completed', certificates: rows.length, removed: stale.length, ms: Date.now() - started }));
    return { certificates: rows.length, removed: stale.length };
  } catch (err) {
    console.log(JSON.stringify({ event: 'backup_failed', reason: `${err.name}: ${err.message}`.slice(0, 200), ms: Date.now() - started }));
    throw err; // the run is marked failed (Lambda Errors metric + backup_failed alarm)
  }
}
