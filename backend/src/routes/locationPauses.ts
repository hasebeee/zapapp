import { Router, Response } from 'express';
import { randomInt, timingSafeEqual } from 'crypto';
import pool from '../db';
import { sendPush, PushNotification } from '../push';
import { AuthRequest, DeviceRow, LocationPauseRequestRow } from '../types';

const router = Router();

// パスワード（6桁）の有効期限と、間違えられる回数
const CODE_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_FAILED_ATTEMPTS = 5;

// 本人向けのレスポンスにはパスワードを含めない
const OWNER_COLUMNS = `
  p.id, p.owner_user_id, p.controller_user_id, p.duration_minutes, p.reason, p.status,
  p.code_expires_at, p.failed_attempts, p.created_at, p.responded_at, p.starts_at, p.ends_at`;

function formatDuration(minutes: number): string {
  const days = Math.floor(minutes / 1440);
  const hours = Math.floor((minutes % 1440) / 60);
  const mins = minutes % 60;
  return [days && `${days}日`, hours && `${hours}時間`, mins && `${mins}分`].filter(Boolean).join('') || '0分';
}

function formatTime(date: Date): string {
  return date.toLocaleString('ja-JP', {
    timeZone: 'Asia/Tokyo',
    month: 'numeric',
    day: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
  });
}

async function displayName(userId: string): Promise<string> {
  const result = await pool.query<{ display_name: string; email: string }>(
    `SELECT display_name, email FROM users WHERE id = $1`,
    [userId]
  );
  const user = result.rows[0];
  return user?.display_name || user?.email || '相手';
}

async function pushToUser(userId: string, notification: PushNotification, data: Record<string, string>): Promise<void> {
  try {
    const devicesResult = await pool.query<DeviceRow>(`SELECT * FROM devices WHERE user_id = $1`, [userId]);
    await Promise.all(
      devicesResult.rows.map((device) =>
        sendPush(device, notification, data).catch((err) => {
          console.error(`[location_pauses] Push failed for device ${device.id}:`, err);
        })
      )
    );
  } catch (err) {
    console.error(`[location_pauses] Push error user=${userId}:`, err);
  }
}

function codesMatch(input: string, expected: string): boolean {
  const a = Buffer.from(input);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

// ──────────────────────────────────────────────
// GET /location_pauses/mine  — 自分が出した停止申請（本人）
// 監視者の情報付き。パスワードは含めない
// ──────────────────────────────────────────────
router.get('/mine', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  try {
    const result = await pool.query(
      `SELECT ${OWNER_COLUMNS},
         json_build_object('id', u.id, 'email', u.email, 'display_name', u.display_name) AS controller_user
       FROM location_pause_requests p
       JOIN users u ON u.id = p.controller_user_id
       WHERE p.owner_user_id = $1
       ORDER BY p.created_at DESC
       LIMIT 20`,
      [userId]
    );
    res.json(result.rows);
  } catch (err) {
    console.error('[GET /location_pauses/mine] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// GET /location_pauses/incoming  — 自分宛ての停止申請（監視者）
// 申請者の情報と、発行済みならパスワード付き
// ──────────────────────────────────────────────
router.get('/incoming', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  try {
    const result = await pool.query(
      `SELECT p.*,
         json_build_object('id', u.id, 'email', u.email, 'display_name', u.display_name) AS owner_user
       FROM location_pause_requests p
       JOIN users u ON u.id = p.owner_user_id
       WHERE p.controller_user_id = $1
       ORDER BY p.created_at DESC
       LIMIT 20`,
      [userId]
    );
    res.json(result.rows);
  } catch (err) {
    console.error('[GET /location_pauses/incoming] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses  — 停止を申請（本人）
// body: { controller_user_id, duration_minutes, reason? }
// ──────────────────────────────────────────────
router.post('/', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { controller_user_id, duration_minutes, reason } = req.body as {
    controller_user_id?: string;
    duration_minutes?: number;
    reason?: string | null;
  };

  if (!controller_user_id || !Number.isInteger(duration_minutes) || duration_minutes! < 10 || duration_minutes! > 10080) {
    res.status(400).json({ error: 'controller_user_id and duration_minutes (10-10080) are required' });
    return;
  }

  try {
    const relResult = await pool.query(
      `SELECT id FROM relationships WHERE owner_user_id = $1 AND controller_user_id = $2 AND status = 'active'`,
      [userId, controller_user_id]
    );
    if (relResult.rows.length === 0) {
      res.status(403).json({ error: 'No active relationship with this controller' });
      return;
    }

    const openResult = await pool.query(
      `SELECT id FROM location_pause_requests WHERE owner_user_id = $1 AND status IN ('pending', 'issued')`,
      [userId]
    );
    if (openResult.rows.length > 0) {
      res.status(409).json({ error: '対応待ちの申請があります。取り消してから申請し直してください' });
      return;
    }

    const result = await pool.query<LocationPauseRequestRow>(
      `INSERT INTO location_pause_requests (id, owner_user_id, controller_user_id, duration_minutes, reason, status, created_at)
       VALUES (uuid_generate_v4(), $1, $2, $3, $4, 'pending', NOW())
       RETURNING id`,
      [userId, controller_user_id, duration_minutes, reason?.trim() || null]
    );
    const requestId = result.rows[0].id;
    console.log(`[POST /location_pauses] Requested id=${requestId} owner=${userId} controller=${controller_user_id}`);

    const ownerName = await displayName(userId);
    await pushToUser(
      controller_user_id,
      {
        title: '⏸ 場所でZapの停止申請',
        body: `${ownerName}さんが${formatDuration(duration_minutes!)}の停止を申請しています`,
      },
      { pauseRequestId: requestId, type: 'pause_requested' }
    );

    const row = await pool.query(`SELECT ${OWNER_COLUMNS} FROM location_pause_requests p WHERE p.id = $1`, [requestId]);
    res.status(201).json(row.rows[0]);
  } catch (err) {
    console.error('[POST /location_pauses] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses/:id/cancel  — 申請を取り消す（本人）
// ──────────────────────────────────────────────
router.post('/:id/cancel', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { id } = req.params;
  try {
    const result = await pool.query(
      `UPDATE location_pause_requests SET status = 'cancelled'
       WHERE id = $1 AND owner_user_id = $2 AND status IN ('pending', 'issued')`,
      [id, userId]
    );
    if (result.rowCount === 0) {
      res.status(409).json({ error: 'この申請は取り消せません' });
      return;
    }
    res.json({ ok: true });
  } catch (err) {
    console.error('[POST /location_pauses/:id/cancel] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses/:id/issue  — パスワードを発行（監視者）
// ──────────────────────────────────────────────
router.post('/:id/issue', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { id } = req.params;
  try {
    const code = randomInt(0, 1_000_000).toString().padStart(6, '0');
    const result = await pool.query<LocationPauseRequestRow>(
      `UPDATE location_pause_requests
       SET status = 'issued', code = $1, code_expires_at = $2, responded_at = NOW()
       WHERE id = $3 AND controller_user_id = $4 AND status = 'pending'
       RETURNING *`,
      [code, new Date(Date.now() + CODE_TTL_MS), id, userId]
    );
    if (result.rows.length === 0) {
      res.status(409).json({ error: 'この申請にはパスワードを発行できません' });
      return;
    }
    const request = result.rows[0];
    console.log(`[POST /location_pauses/:id/issue] Issued id=${id} controller=${userId}`);

    const controllerName = await displayName(userId);
    await pushToUser(
      request.owner_user_id,
      {
        title: '🔑 停止のパスワードが発行されました',
        body: `${controllerName}さんからパスワードを聞いて、アプリに入力してください`,
      },
      { pauseRequestId: id, type: 'pause_code_issued' }
    );

    res.json(request);
  } catch (err) {
    console.error('[POST /location_pauses/:id/issue] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses/:id/deny  — 申請を却下（監視者）
// ──────────────────────────────────────────────
router.post('/:id/deny', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { id } = req.params;
  try {
    const result = await pool.query<LocationPauseRequestRow>(
      `UPDATE location_pause_requests SET status = 'denied', responded_at = NOW()
       WHERE id = $1 AND controller_user_id = $2 AND status IN ('pending', 'issued')
       RETURNING *`,
      [id, userId]
    );
    if (result.rows.length === 0) {
      res.status(409).json({ error: 'この申請は却下できません' });
      return;
    }

    const controllerName = await displayName(userId);
    await pushToUser(
      result.rows[0].owner_user_id,
      { title: '🚫 停止の申請が却下されました', body: `${controllerName}さんが申請を却下しました` },
      { pauseRequestId: id, type: 'pause_denied' }
    );

    res.json(result.rows[0]);
  } catch (err) {
    console.error('[POST /location_pauses/:id/deny] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses/:id/redeem  — パスワードを入力して停止を始める（本人）
// body: { code }
// ──────────────────────────────────────────────
router.post('/:id/redeem', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { id } = req.params;
  const code = String(req.body?.code ?? '').trim();

  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    // 同時に入力された時に失敗回数を正しく数えるため、行をロックする
    const result = await client.query<LocationPauseRequestRow>(
      `SELECT * FROM location_pause_requests WHERE id = $1 AND owner_user_id = $2 FOR UPDATE`,
      [id, userId]
    );
    const request = result.rows[0];

    if (!request || request.status !== 'issued' || !request.code) {
      await client.query('ROLLBACK');
      res.status(409).json({ error: 'この申請にはパスワードを入力できません' });
      return;
    }

    if (request.code_expires_at && request.code_expires_at.getTime() < Date.now()) {
      await client.query(`UPDATE location_pause_requests SET status = 'expired' WHERE id = $1`, [id]);
      await client.query('COMMIT');
      res.status(410).json({ error: 'パスワードの有効期限が切れています。申請し直してください' });
      return;
    }

    if (!codesMatch(code, request.code)) {
      const attempts = request.failed_attempts + 1;
      const locked = attempts >= MAX_FAILED_ATTEMPTS;
      await client.query(
        `UPDATE location_pause_requests SET failed_attempts = $1, status = $2 WHERE id = $3`,
        [attempts, locked ? 'expired' : 'issued', id]
      );
      await client.query('COMMIT');
      res.status(400).json({
        error: locked
          ? `パスワードを${MAX_FAILED_ATTEMPTS}回間違えたため、この申請は無効になりました`
          : `パスワードが違います（あと${MAX_FAILED_ATTEMPTS - attempts}回）`,
      });
      return;
    }

    const startsAt = new Date();
    const endsAt = new Date(startsAt.getTime() + request.duration_minutes * 60 * 1000);
    await client.query(
      `UPDATE location_pause_requests SET status = 'used', starts_at = $1, ends_at = $2 WHERE id = $3`,
      [startsAt, endsAt, id]
    );

    // 確認中・予告済みの滞在は、停止明けに最初から数え直す
    await client.query(
      `UPDATE location_presences
       SET status = 'inside', check_sent_at = NULL, warned_at = NULL
       WHERE owner_user_id = $1 AND exited_at IS NULL AND status IN ('inside', 'confirming')`,
      [userId]
    );

    await client.query('COMMIT');
    console.log(`[POST /location_pauses/:id/redeem] Paused owner=${userId} until=${endsAt.toISOString()}`);

    const ownerName = await displayName(userId);
    await pushToUser(
      request.controller_user_id,
      {
        title: '⏸ 場所でZapが停止されました',
        body: `${ownerName}さんが${formatTime(endsAt)}まで停止しました`,
      },
      { pauseRequestId: id, type: 'pause_started' }
    );

    const row = await pool.query(`SELECT ${OWNER_COLUMNS} FROM location_pause_requests p WHERE p.id = $1`, [id]);
    res.json(row.rows[0]);
  } catch (err) {
    await client.query('ROLLBACK');
    console.error('[POST /location_pauses/:id/redeem] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  } finally {
    client.release();
  }
});

// ──────────────────────────────────────────────
// POST /location_pauses/:id/end  — 停止を早めに終える（本人）
// ──────────────────────────────────────────────
router.post('/:id/end', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { id } = req.params;
  try {
    const result = await pool.query<LocationPauseRequestRow>(
      `UPDATE location_pause_requests SET ends_at = NOW()
       WHERE id = $1 AND owner_user_id = $2 AND status = 'used' AND ends_at > NOW()
       RETURNING *`,
      [id, userId]
    );
    if (result.rows.length === 0) {
      res.status(409).json({ error: '停止中ではありません' });
      return;
    }

    const ownerName = await displayName(userId);
    await pushToUser(
      result.rows[0].controller_user_id,
      { title: '▶️ 場所でZapが再開されました', body: `${ownerName}さんが停止を早めに終えました` },
      { pauseRequestId: id, type: 'pause_ended' }
    );

    res.json({ ok: true });
  } catch (err) {
    console.error('[POST /location_pauses/:id/end] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

export default router;
