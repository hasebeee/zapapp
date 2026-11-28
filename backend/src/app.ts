import express from 'express';
import cors from 'cors';
import dotenv from 'dotenv';
import { cert, getApps, initializeApp, Credential, ServiceAccount } from 'firebase-admin/app';

import { authMiddleware } from './middleware/auth';
import { initAPNs } from './apns';
import { initFCM } from './fcm';
import { privacyPolicyHtml } from './privacyPolicyHtml';
import invitesRouter from './routes/invites';
import tasksRouter from './routes/tasks';
import zapRequestsRouter from './routes/zapRequests';
import relationshipsRouter from './routes/relationships';
import ownersRouter from './routes/owners';
import meRouter from './routes/me';
import devicesRouter from './routes/devices';
import giftsRouter from './routes/gifts';
import packagesRouter from './routes/packages';
import locationRulesRouter from './routes/locationRules';
import locationExclusionsRouter from './routes/locationExclusions';
import locationPausesRouter from './routes/locationPauses';

dotenv.config();

// ──────────────────────────────────────────────
// Firebase Admin SDK 初期化
// ──────────────────────────────────────────────
if (!getApps().length) {
  let credential: Credential;

  if (process.env.FIREBASE_SERVICE_ACCOUNT_BASE64) {
    // base64エンコードされたサービスアカウントJSONを使用（改行問題を回避）
    try {
      const json = Buffer.from(process.env.FIREBASE_SERVICE_ACCOUNT_BASE64, 'base64').toString('utf-8');
      const serviceAccount = JSON.parse(json);
      credential = cert(serviceAccount);
      console.log('[Firebase] Initialized with FIREBASE_SERVICE_ACCOUNT_BASE64, project_id:', serviceAccount.project_id);
    } catch (e) {
      console.error('[Firebase] Failed to parse FIREBASE_SERVICE_ACCOUNT_BASE64:', e);
      process.exit(1);
    }
  } else {
    // 個別の環境変数を使用（フォールバック）
    const privateKey = process.env.FIREBASE_PRIVATE_KEY
      ? process.env.FIREBASE_PRIVATE_KEY.replace(/\\n/g, '\n')
      : undefined;
    console.log('[Firebase] projectId:', process.env.FIREBASE_PROJECT_ID);
    console.log('[Firebase] clientEmail:', process.env.FIREBASE_CLIENT_EMAIL);
    console.log('[Firebase] privateKey length:', privateKey?.length ?? 0);
    credential = cert({
      project_id: process.env.FIREBASE_PROJECT_ID,
      client_email: process.env.FIREBASE_CLIENT_EMAIL,
      private_key: privateKey,
      private_key_id: process.env.FIREBASE_PRIVATE_KEY_ID,
    } as ServiceAccount);
    console.log('[Firebase] Initialized with individual env vars');
  }

  const projectId = process.env.FIREBASE_SERVICE_ACCOUNT_BASE64
    ? JSON.parse(Buffer.from(process.env.FIREBASE_SERVICE_ACCOUNT_BASE64, 'base64').toString('utf-8')).project_id
    : process.env.FIREBASE_PROJECT_ID;
  console.log('[Firebase] Using projectId:', projectId);
  initializeApp({ credential, projectId });

  // Android 向けプッシュ通知 (FCM) は同じサービスアカウント認証情報を利用する
  initFCM(credential, projectId);
  console.log('[FCM] Initialized with projectId:', projectId);
}

// ──────────────────────────────────────────────
// APNs 初期化
// ──────────────────────────────────────────────
const apnsPrivateKey = process.env.APNS_PRIVATE_KEY?.replace(/\\n/g, '\n');
if (!apnsPrivateKey || !process.env.APNS_KEY_ID || !process.env.APNS_TEAM_ID || !process.env.APNS_BUNDLE_ID) {
  console.warn('[APNs] Missing env vars: APNS_PRIVATE_KEY, APNS_KEY_ID, APNS_TEAM_ID, APNS_BUNDLE_ID');
} else {
  initAPNs(apnsPrivateKey, process.env.APNS_KEY_ID, process.env.APNS_TEAM_ID, process.env.APNS_BUNDLE_ID);
  console.log(`[APNs] Initialized keyId=${process.env.APNS_KEY_ID} teamId=${process.env.APNS_TEAM_ID} bundleId=${process.env.APNS_BUNDLE_ID}`);
}

// ──────────────────────────────────────────────
// Express アプリ
// ──────────────────────────────────────────────
const app = express();

app.use(cors());
app.use(express.json());

// ヘルスチェック（認証不要）
app.get('/health', (_req, res) => {
  console.log('[health] ping');
  res.json({ status: 'ok', timestamp: new Date().toISOString() });
});

// プライバシーポリシー（認証不要、Google Play審査用に公開）
app.get('/privacy', (_req, res) => {
  res.type('html').send(privacyPolicyHtml);
});

// 全APIに認証ミドルウェアを適用
app.use(authMiddleware);

// ルーティング
app.use('/invites', invitesRouter);
app.use('/tasks', tasksRouter);
app.use('/zap_requests', zapRequestsRouter);
app.use('/relationships', relationshipsRouter);
app.use('/owners', ownersRouter);
app.use('/me', meRouter);
app.use('/devices', devicesRouter);
app.use('/gifts', giftsRouter);
app.use('/packages', packagesRouter);
app.use('/location_rules', locationRulesRouter);
app.use('/location_exclusions', locationExclusionsRouter);
app.use('/location_pauses', locationPausesRouter);

// 404ハンドラ
app.use((_req, res) => {
  res.status(404).json({ error: 'Not found' });
});

// グローバルエラーハンドラ
app.use((err: Error, _req: express.Request, res: express.Response, _next: express.NextFunction) => {
  console.error('Unhandled error:', err);
  res.status(500).json({ error: 'Internal server error' });
});

export default app;
