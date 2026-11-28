// DynamoDB table "certificates-replica": a copy of the certificates outside Supabase.
//   - Kept up to date by the certificate-backup Lambda (full sync every 15 min from EventBridge
//     Scheduler, plus an instant update on every CertificateIssued / CertificateRevoked event).
//   - Used by GET /certificates/verify/{code} when Supabase cannot be reached, so certificates
//     can still be checked during a database outage.
// It holds only what the public verify page shows anyway (name, workshop, dates, revoked) plus
// IDs: no email addresses, no user IDs, no revoke reasons.
// Key: verificationCode (the lookup the fallback needs).

import { DynamoDBClient, GetItemCommand, BatchWriteItemCommand, ScanCommand } from '@aws-sdk/client-dynamodb';
import { awsClientOptions } from './aws.js';

const table = () => process.env.REPLICA_TABLE;
let client;
const ddb = () => (client ??= new DynamoDBClient(awsClientOptions()));
const opts = () => ({ abortSignal: AbortSignal.timeout(3000) });

const S = (v) => (v == null ? { NULL: true } : { S: String(v) });
const iso = (d) => (d ? new Date(d).toISOString() : null);
const fromItem = (item) => Object.fromEntries(Object.entries(item).map(([k, v]) => [k, v.NULL ? null : v.S]));

export function toItem(c, syncedAt) {
  return {
    verificationCode: S(c.verification_code),
    certificateId: S(c.certificate_id),
    attendeeName: S(c.attendee_name),
    workshopTitle: S(c.workshop_title),
    workshopId: S(c.workshop_id),
    issuedAt: S(iso(c.issued_at)),
    revokedAt: S(iso(c.revoked_at)),
    syncedAt: S(syncedAt),
  };
}

export async function getReplica(code) {
  const out = await ddb().send(new GetItemCommand({ TableName: table(), Key: { verificationCode: { S: code } } }), opts());
  return out.Item ? fromItem(out.Item) : null;
}

// BatchWriteItem takes 25 requests at a time; unprocessed ones are retried a few times.
async function batchWrite(requests) {
  for (let i = 0; i < requests.length; i += 25) {
    let pending = { [table()]: requests.slice(i, i + 25) };
    for (let attempt = 0; attempt < 5 && pending[table()]?.length; attempt++) {
      const out = await ddb().send(new BatchWriteItemCommand({ RequestItems: pending }), { abortSignal: AbortSignal.timeout(10000) });
      pending = out.UnprocessedItems || {};
      if (pending[table()]?.length) await new Promise((r) => setTimeout(r, 200 * (attempt + 1)));
    }
    if (pending[table()]?.length) throw new Error(`${pending[table()].length} items not written to ${table()}`);
  }
}

export const putItems = (items) => batchWrite(items.map((Item) => ({ PutRequest: { Item } })));
export const deleteCodes = (codes) =>
  batchWrite(codes.map((code) => ({ DeleteRequest: { Key: { verificationCode: { S: code } } } })));

export async function listCodes() {
  const codes = [];
  let ExclusiveStartKey;
  do {
    const out = await ddb().send(new ScanCommand({
      TableName: table(), ProjectionExpression: 'verificationCode', ExclusiveStartKey,
    }), { abortSignal: AbortSignal.timeout(10000) });
    for (const item of out.Items || []) codes.push(item.verificationCode.S);
    ExclusiveStartKey = out.LastEvaluatedKey;
  } while (ExclusiveStartKey);
  return codes;
}
