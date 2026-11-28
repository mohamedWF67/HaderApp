// Certificate Service - Express app (Mohamed Waleed)
//
//   GET  /certificates/eligibility/:workshopId   attendee
//   POST /certificates   { "workshopId": "..." } attendee
//   GET  /certificates/me                        attendee
//   GET  /certificates/:id                       attendee who owns it  -> PDF
//   GET  /certificates/verify/:code              anyone (no login)
//   GET  /certificates/workshop/:workshopId      organizer of that workshop
//   PATCH /certificates/:id/revoke { "reason" }  organizer of that workshop
//
// Runs inside Lambda through index.js (serverless-http), or locally with server.js.

import crypto from 'node:crypto';
import express from 'express';
import { getUser, AuthError } from './auth.js';
import * as db from './db.js';
import { getAttendance, getWorkshop, sendEmail, sendRevokedEmail, UpstreamError } from './services.js';
import { makePdf } from './pdf.js';
import { publishEvent } from './events.js';
import { getReplica } from './replica.js';

const ALLOWED_ORIGINS = (process.env.FRONTEND_ORIGIN || '').split(',').map((o) => o.trim()).filter(Boolean);

class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const app = express();
app.disable('x-powered-by'); // don't advertise the framework
app.set('trust proxy', false); // the caller IP comes from API Gateway (req.sourceIp), not from headers

// ---------- CORS: echo the caller's origin only if it is on the list, never "*" ----------
app.use((req, res, next) => {
  const origin = req.headers.origin;
  res.set({
    'Access-Control-Allow-Origin': ALLOWED_ORIGINS.includes(origin) ? origin : ALLOWED_ORIGINS[0],
    'Access-Control-Allow-Headers': 'Content-Type,Authorization',
    'Access-Control-Allow-Methods': 'GET,POST,PATCH,OPTIONS',
    Vary: 'Origin',
  });
  if (req.method === 'OPTIONS') return res.status(204).end();
  next();
});

// ---------- rate limits (per caller IP, per minute) ----------
// Stricter on /verify (stops verification codes being guessed, threat 4) and on generating;
// a general limit on everything else (floods, threat 6). Values can be changed with env vars.
const LIMITS = {
  verify: Number(process.env.RATE_LIMIT_VERIFY || 10),
  generate: Number(process.env.RATE_LIMIT_GENERATE || 10),
  other: Number(process.env.RATE_LIMIT_OTHER || 60),
};

async function rateLimit(req, res, next) {
  const ip = req.sourceIp || req.socket?.remoteAddress || 'unknown';
  const route = req.method === 'GET' && req.path.startsWith('/certificates/verify/') ? 'verify'
    : req.method === 'POST' && req.path.replace(/\/$/, '') === '/certificates' ? 'generate' : 'other';
  let hits;
  try {
    hits = await db.countHit(`cert:${route}:${ip}`);
  } catch (err) {
    // If the counter cannot be reached, let the request through rather than block everyone.
    console.log(JSON.stringify({ event: 'rate_limit_error', message: err.message }));
    return next();
  }
  if (hits <= LIMITS[route]) return next();
  console.log(JSON.stringify({ event: 'rate_limited', route, ip, hits }));
  const retryAfter = 60 - new Date().getUTCSeconds();
  res.set('Retry-After', String(retryAfter));
  res.status(429).json({ error: `Too many requests. Try again in ${retryAfter} seconds.` });
}
app.use(rateLimit); // 429 before any other work

// ---------- auth middleware ----------
async function requireLogin(req, res, next) {
  req.user = await getUser(req); // checks the Supabase login token (401 if missing/invalid)
  next();
}

// Role comes from public.profiles (never from the request). Wrong role -> 403 + log.
const requireRole = (role) => (req, res, next) => {
  if (req.user.role !== role) {
    console.log(JSON.stringify({ event: 'role_denied', userId: req.user.userId, role: req.user.role || 'none', needed: role, path: req.path }));
    throw new ApiError(403, role === 'attendee' ? 'Only attendees can do this' : 'Only organizers can do this');
  }
  next();
};
const attendee = requireRole('attendee');
const organizer = requireRole('organizer');

// Organizer ownership: the workshop (from the Registration service) must be theirs.
async function mustOwnWorkshop(user, workshopId) {
  const workshop = await getWorkshop(workshopId, user.token);
  if (!workshop) throw new ApiError(404, 'Workshop not found');
  if (String(workshop.organizerId) !== user.userId) {
    console.log(JSON.stringify({ event: 'organizer_access_denied', workshopId, userId: user.userId }));
    throw new ApiError(403, 'Only the organizer of this workshop can do this');
  }
  return workshop;
}

// ---------- business logic ----------
async function checkEligibility(user, workshopId) {
  const a = await getAttendance(workshopId, user.userId, user.token);
  if (!a) throw new ApiError(404, 'Workshop not found or you are not registered');
  const existing = await db.findByAttendee(user.userId, workshopId);
  return {
    workshopId,
    totalSessions: a.totalSessions,
    attendedSessions: a.attendedSessions,
    eligible: a.totalSessions > 0 && a.attendedSessions >= a.totalSessions,
    certificateId: existing?.certificate_id || null,
    revoked: Boolean(existing?.revoked_at),
  };
}

const validWorkshopId = (id) => /^\d{1,9}$/.test(id); // workshop_id is int4
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// ---------- routes ----------
const router = express.Router();

// Public: anyone can check a certificate code (only what is printed on it is returned)
router.get('/verify/:code', async (req, res) => {
  const { code } = req.params;
  if (!/^[A-Za-z0-9_-]{20}$/.test(code)) {
    console.log(JSON.stringify({ event: 'certificate_verify_failed' }));
    throw new ApiError(404, 'No certificate matches this code');
  }
  let cert;
  try {
    cert = await db.findByCode(code);
  } catch (err) {
    // Supabase unreachable: answer from the DynamoDB replica instead (see replica.js)
    if (!process.env.REPLICA_TABLE) throw err;
    console.log(JSON.stringify({ event: 'verify_db_unavailable', reason: err.message.slice(0, 120) }));
    let copy = null;
    try {
      copy = await getReplica(code);
    } catch (replicaErr) {
      console.log(JSON.stringify({ event: 'verify_replica_failed', reason: replicaErr.message.slice(0, 120) }));
    }
    // Not in the replica either: it may be newer than the last sync, so do NOT say "not found"
    if (!copy) throw new ApiError(503, 'Verification is temporarily unavailable. Please try again in a few minutes.');
    console.log(JSON.stringify({ event: 'certificate_verify_from_replica', certificateId: copy.certificateId }));
    return res.json({
      valid: !copy.revokedAt,
      revoked: Boolean(copy.revokedAt),
      revokedAt: copy.revokedAt,
      attendeeName: copy.attendeeName,
      workshopTitle: copy.workshopTitle,
      issuedAt: copy.issuedAt,
      source: 'replica', // tells the verifier this came from the backup copy
      replicaSyncedAt: copy.syncedAt,
    });
  }
  if (!cert) {
    console.log(JSON.stringify({ event: 'certificate_verify_failed' }));
    throw new ApiError(404, 'No certificate matches this code');
  }
  if (cert.revoked_at) {
    console.log(JSON.stringify({ event: 'certificate_verify_revoked', certificateId: cert.certificate_id }));
  }
  // Public: only what is printed on the certificate, plus whether it was revoked (not who or why)
  res.json({
    valid: !cert.revoked_at,
    revoked: Boolean(cert.revoked_at),
    revokedAt: cert.revoked_at || null,
    attendeeName: cert.attendee_name,
    workshopTitle: cert.workshop_title,
    issuedAt: cert.issued_at,
  });
});

// Everything below needs a login; each route then checks the role it needs
router.use(requireLogin);

router.get('/eligibility/:workshopId', attendee, async (req, res) => {
  if (!validWorkshopId(req.params.workshopId)) throw new ApiError(400, 'workshopId is not valid');
  res.json(await checkEligibility(req.user, req.params.workshopId));
});

router.post('/', attendee, async (req, res) => {
  const user = req.user;
  const workshopId = String(req.body?.workshopId ?? '');
  if (!validWorkshopId(workshopId)) throw new ApiError(400, 'workshopId is not valid');

  const existing = await db.findByAttendee(user.userId, workshopId);
  if (existing?.revoked_at) throw new ApiError(409, 'Your certificate for this workshop was revoked; contact the organizer');
  if (existing) throw new ApiError(409, 'You already have a certificate for this workshop');
  const e = await checkEligibility(user, workshopId);
  if (!e.eligible) {
    throw new ApiError(403, `You attended ${e.attendedSessions} of ${e.totalSessions} sessions; all are required`);
  }
  const workshop = await getWorkshop(workshopId, user.token);
  if (!workshop) throw new ApiError(404, 'Workshop not found');

  const cert = await db.insert({
    certificateId: crypto.randomUUID(), // hard to guess (threat 3)
    workshopId,
    attendeeId: user.userId,
    attendeeName: user.name,
    workshopTitle: workshop.title,
    verificationCode: crypto.randomBytes(15).toString('base64url'), // 20 chars, hard to guess (threat 4)
  });
  if (!cert) throw new ApiError(409, 'You already have a certificate for this workshop'); // two clicks at once

  console.log(JSON.stringify({ event: 'certificate_issued', certificateId: cert.certificate_id, userId: user.userId }));
  await publishEvent('CertificateIssued', { certificateId: cert.certificate_id, workshopId: Number(workshopId) });
  const emailSent = await sendEmail(user.email, user.name, cert);
  res.status(201).json({ ...cert, emailSent });
});

router.get('/me', attendee, async (req, res) => {
  res.json({ certificates: await db.listByAttendee(req.user.userId) });
});

// ---------- organizer: see and revoke the certificates of their own workshop ----------
router.get('/workshop/:workshopId', organizer, async (req, res) => {
  const { workshopId } = req.params;
  if (!validWorkshopId(workshopId)) throw new ApiError(400, 'workshopId is not valid');
  const workshop = await mustOwnWorkshop(req.user, workshopId);
  const rows = await db.listByWorkshop(workshopId);
  res.json({
    workshopId,
    workshopTitle: workshop.title,
    certificates: rows.map((c) => ({
      certificateId: c.certificate_id,
      attendeeName: c.attendee_name,
      issuedAt: c.issued_at,
      revokedAt: c.revoked_at,
      revokeReason: c.revoke_reason,
    })),
  });
});

router.patch('/:id/revoke', organizer, async (req, res) => {
  const { id } = req.params;
  if (!UUID.test(id)) throw new ApiError(404, 'Certificate not found');
  const reason = typeof req.body?.reason === 'string' ? req.body.reason.trim() : '';
  if (reason.length < 3 || reason.length > 200) throw new ApiError(400, 'reason is required (3-200 characters)');

  const cert = await db.findById(id);
  if (!cert) throw new ApiError(404, 'Certificate not found');
  await mustOwnWorkshop(req.user, String(cert.workshop_id)); // 403 if not their workshop
  if (cert.revoked_at) throw new ApiError(409, 'This certificate is already revoked');

  const updated = await db.revoke(id, req.user.userId, reason);
  if (!updated) throw new ApiError(409, 'This certificate is already revoked'); // two clicks at once
  console.log(JSON.stringify({ event: 'certificate_revoked', certificateId: id, workshopId: cert.workshop_id, userId: req.user.userId }));
  await publishEvent('CertificateRevoked', { certificateId: id, workshopId: Number(cert.workshop_id) });

  // Tell the attendee (Brevo). A failed lookup or email never undoes the revoke.
  let emailSent = false;
  try {
    emailSent = await sendRevokedEmail(await db.getRevokedEmail(id), cert, updated.revoke_reason);
  } catch (err) {
    console.log(JSON.stringify({ event: 'email_failed', kind: 'revoked', certificateId: id, reason: err.message }));
  }
  res.json({ certificateId: id, revoked: true, revokedAt: updated.revoked_at, reason: updated.revoke_reason, emailSent });
});

// ---------- attendee: download their own PDF ----------
router.get('/:id', attendee, async (req, res) => {
  const { id } = req.params;
  if (!UUID.test(id)) throw new ApiError(404, 'Certificate not found');
  const cert = await db.findById(id);
  if (!cert) throw new ApiError(404, 'Certificate not found');
  if (cert.attendee_id !== req.user.userId) {
    console.log(JSON.stringify({ event: 'certificate_access_denied', certificateId: id, userId: req.user.userId }));
    throw new ApiError(403, 'This certificate belongs to another user'); // threat 3
  }
  if (cert.revoked_at) throw new ApiError(410, 'This certificate was revoked by the organizer');
  console.log(JSON.stringify({ event: 'certificate_downloaded', certificateId: id, userId: req.user.userId }));
  res.set('Content-Disposition', 'attachment; filename="certificate.pdf"');
  res.type('application/pdf').send(Buffer.from(await makePdf(cert)));
});

// JSON bodies. Locally express.json() parses them; through Lambda, serverless-http hands
// Express the raw body as a Buffer, so it is parsed here (same 10 kB cap, 400 on bad JSON).
const MAX_BODY = 10 * 1024;
function lambdaBody(req, res, next) {
  if (!Buffer.isBuffer(req.body) && typeof req.body !== 'string') return next();
  const raw = req.body.toString('utf8');
  if (Buffer.byteLength(raw) > MAX_BODY) return next(new ApiError(413, 'Request body is too large'));
  if (raw.trim() === '') { req.body = undefined; return next(); }
  try { req.body = JSON.parse(raw); } catch { return next(new ApiError(400, 'Body must be JSON')); }
  next();
}

app.use('/certificates', express.json({ limit: '10kb' }), lambdaBody, router);

// ---------- 404 + errors (Express 5 passes async errors here automatically) ----------
app.use((req, res) => res.status(404).json({ error: 'Route not found' }));

// eslint-disable-next-line no-unused-vars
app.use((err, req, res, next) => {
  if (err instanceof AuthError) return res.status(401).json({ error: err.message });
  if (err instanceof ApiError) return res.status(err.status).json({ error: err.message });
  if (err instanceof UpstreamError) {
    console.log(JSON.stringify({ event: 'upstream_unavailable', service: err.service, reason: err.reason, path: req.path }));
    return res.status(503).json({ error: err.message });
  }
  if (err.type === 'entity.parse.failed') return res.status(400).json({ error: 'Body must be JSON' });
  if (err.type === 'entity.too.large') return res.status(413).json({ error: 'Request body is too large' });
  console.error(JSON.stringify({ event: 'error', message: err.message }));
  res.status(500).json({ error: 'Something went wrong' }); // never leak internal details
});

export default app;
