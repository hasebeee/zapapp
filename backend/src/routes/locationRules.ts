import { Router, Response } from 'express';
import pool from '../db';
import { sendPush } from '../push';
import { sendZapSequence } from '../pavlok';
import { distanceMeters } from '../geo';
import {
  AuthRequest,
  DeviceRow,
  LocationExclusionRow,
  LocationPresenceRow,
  LocationRuleKind,
  LocationRuleRow,
} from '../types';

const router = Router();

// iOS のジオフェンスは1アプリ20か所まで（コンビニ自動検出はジオフェンスを使わないので数えない）
const MAX_PLACES_PER_USER = 20;

// 同じ店に居続けているとみなす距離（入場通知の重複判定用）
const SAME_STORE_METERS = 50;

// 端末から届いた到着時刻をどこまで遡って信用するか
const MAX_ARRIVAL_AGE_MS = 12 * 60 * 60 * 1000;

async function findOwnRule(ruleId: string, userId: string): Promise<LocationRuleRow | null> {
  const result = await pool.query<LocationRuleRow>(
    `SELECT * FROM location_rules WHERE id = $1 AND owner_user_id = $2`,
    [ruleId, userId]
  );
  return result.rows[0] ?? null;
}

function isValidLatLng(latitude: unknown, longitude: unknown): latitude is number {
  return (
    typeof latitude === 'number' && latitude >= -90 && latitude <= 90 &&
    typeof longitude === 'number' && longitude >= -180 && longitude <= 180
  );
}

/** 滞在時間と予告通知の組み合わせを検証する。問題があればエラーメッセージを返す */
function validateTiming(dwellMinutes: unknown, notifyBeforeMinutes: unknown): string | null {
  if (!Number.isInteger(dwellMinutes) || (dwellMinutes as number) < 1 || (dwellMinutes as number) > 720) {
    return 'dwell_minutes must be 1-720';
  }
  if (!Number.isInteger(notifyBeforeMinutes) || (notifyBeforeMinutes as number) < 0) {
    return 'notify_before_minutes must be 0 or more';
  }
  if ((notifyBeforeMinutes as number) > 0 && (notifyBeforeMinutes as number) >= (dwellMinutes as number)) {
    return 'notify_before_minutes must be less than dwell_minutes';
  }
  return null;
}

/** 通知に出す場所名。コンビニ自動検出なら検出した店名を使う */
export function placeLabel(rule: Pick<LocationRuleRow, 'title'>, presence?: Pick<LocationPresenceRow, 'place_name'>): string {
  return presence?.place_name ?? rule.title;
}

/** 滞在が確認できた時に Pavlok で Zap し、本人に通知する */
async function zapForStay(rule: LocationRuleRow, presence: LocationPresenceRow): Promise<void> {
  const label = placeLabel(rule, presence);
  let zapped = false;
  try {
    const pavlokResult = await pool.query<{ pavlok_token: string | null }>(
      `SELECT pavlok_token FROM users WHERE id = $1`,
      [rule.owner_user_id]
    );
    const pavlokToken = pavlokResult.rows[0]?.pavlok_token;

    if (pavlokToken) {
      zapped = await sendZapSequence(pavlokToken);
      console.log(`[location] Pavlok zap ${zapped ? 'succeeded' : 'failed'} rule=${rule.id} owner=${rule.owner_user_id}`);
    } else {
      console.log(`[location] No Pavlok token for owner=${rule.owner_user_id}, skipping Pavlok zap`);
    }
  } catch (err) {
    console.error(`[location] Pavlok API error rule=${rule.id}:`, err);
  }

  try {
    const devicesResult = await pool.query<DeviceRow>(
      `SELECT * FROM devices WHERE user_id = $1`,
      [rule.owner_user_id]
    );
    await Promise.all(
      devicesResult.rows.map((device) =>
        sendPush(
          device,
          zapped
            ? {
                title: '⚡ Zapされました！',
                body: `「${label}」に${rule.dwell_minutes}分以上滞在しました`,
              }
            : {
                title: `📍 「${label}」に${rule.dwell_minutes}分以上滞在しました`,
                body: 'Pavlokが未連携、または送信に失敗したためZapできませんでした',
              },
          { ruleId: rule.id, type: 'location_zapped' }
        ).catch((err) => {
          console.error(`[location] Push failed for device ${device.id}:`, err);
        })
      )
    );
  } catch (err) {
    console.error(`[location] Push error rule=${rule.id}:`, err);
  }
}

// ──────────────────────────────────────────────
// GET /location_rules  — 自分の場所ルール一覧
// ──────────────────────────────────────────────
router.get('/', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  try {
    const result = await pool.query<LocationRuleRow>(
      `SELECT * FROM location_rules WHERE owner_user_id = $1 ORDER BY created_at DESC`,
      [userId]
    );
    res.json(result.rows);
  } catch (err) {
    console.error('[GET /location_rules] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_rules  — 場所ルール作成
// kind = 'place'             : title, latitude, longitude, radius_meters が必要
// kind = 'convenience_store' : コンビニ自動検出（1ユーザー1件）
// 共通: dwell_minutes, notify_before_minutes（省略時 0）
// ──────────────────────────────────────────────
router.post('/', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { title, latitude, longitude, radius_meters, dwell_minutes } = req.body as {
    title?: string;
    latitude?: number;
    longitude?: number;
    radius_meters?: number;
    dwell_minutes?: number;
  };
  const kind: LocationRuleKind = req.body.kind ?? 'place';
  const notifyBefore = req.body.notify_before_minutes ?? 0;

  if (kind !== 'place' && kind !== 'convenience_store') {
    res.status(400).json({ error: "kind must be 'place' or 'convenience_store'" });
    return;
  }

  const timingError = validateTiming(dwell_minutes, notifyBefore);
  if (timingError) {
    res.status(400).json({ error: timingError });
    return;
  }

  if (
    kind === 'place' &&
    (!title?.trim() ||
      !isValidLatLng(latitude, longitude) ||
      !Number.isInteger(radius_meters) || radius_meters! < 100 || radius_meters! > 1000)
  ) {
    res.status(400).json({
      error: 'title, latitude, longitude, radius_meters (100-1000) are required',
    });
    return;
  }

  try {
    if (kind === 'place') {
      const countResult = await pool.query<{ count: string }>(
        `SELECT COUNT(*) FROM location_rules WHERE owner_user_id = $1 AND kind = 'place'`,
        [userId]
      );
      if (parseInt(countResult.rows[0].count, 10) >= MAX_PLACES_PER_USER) {
        res.status(409).json({ error: `場所は${MAX_PLACES_PER_USER}か所まで登録できます` });
        return;
      }
    } else {
      const existing = await pool.query(
        `SELECT id FROM location_rules WHERE owner_user_id = $1 AND kind = 'convenience_store'`,
        [userId]
      );
      if (existing.rows.length > 0) {
        res.status(409).json({ error: 'コンビニ自動検出は既に設定されています' });
        return;
      }
    }

    const result = await pool.query<LocationRuleRow>(
      `INSERT INTO location_rules
         (id, owner_user_id, kind, title, latitude, longitude, radius_meters, dwell_minutes, notify_before_minutes, created_at)
       VALUES (uuid_generate_v4(), $1, $2, $3, $4, $5, $6, $7, $8, NOW())
       RETURNING *`,
      kind === 'place'
        ? [userId, kind, title!.trim(), latitude, longitude, radius_meters, dwell_minutes, notifyBefore]
        : [userId, kind, 'コンビニ', null, null, null, dwell_minutes, notifyBefore]
    );
    console.log(`[POST /location_rules] Created rule=${result.rows[0].id} kind=${kind} owner=${userId}`);
    res.status(201).json(result.rows[0]);
  } catch (err) {
    console.error('[POST /location_rules] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// PATCH /location_rules/:ruleId  — 滞在時間・予告通知・名前の変更
// ──────────────────────────────────────────────
router.patch('/:ruleId', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { ruleId } = req.params;
  const { title, dwell_minutes, notify_before_minutes } = req.body as {
    title?: string;
    dwell_minutes?: number;
    notify_before_minutes?: number;
  };

  try {
    const rule = await findOwnRule(ruleId, userId);
    if (!rule) {
      res.status(404).json({ error: 'Location rule not found' });
      return;
    }

    const nextDwell = dwell_minutes ?? rule.dwell_minutes;
    const nextNotify = notify_before_minutes ?? rule.notify_before_minutes;
    const timingError = validateTiming(nextDwell, nextNotify);
    if (timingError) {
      res.status(400).json({ error: timingError });
      return;
    }

    const nextTitle = rule.kind === 'place' && title?.trim() ? title.trim() : rule.title;

    const result = await pool.query<LocationRuleRow>(
      `UPDATE location_rules
       SET title = $1, dwell_minutes = $2, notify_before_minutes = $3
       WHERE id = $4
       RETURNING *`,
      [nextTitle, nextDwell, nextNotify, ruleId]
    );
    res.json(result.rows[0]);
  } catch (err) {
    console.error('[PATCH /location_rules/:ruleId] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// DELETE /location_rules/:ruleId  — 場所ルール削除
// ──────────────────────────────────────────────
router.delete('/:ruleId', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { ruleId } = req.params;
  try {
    const result = await pool.query(
      `DELETE FROM location_rules WHERE id = $1 AND owner_user_id = $2`,
      [ruleId, userId]
    );
    if (result.rowCount === 0) {
      res.status(404).json({ error: 'Location rule not found' });
      return;
    }
    res.status(204).send();
  } catch (err) {
    console.error('[DELETE /location_rules/:ruleId] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_rules/:ruleId/enter  — 場所に入った（端末から）
// place             : ジオフェンスに入った。出ていない滞在が既にあればそれを使う（重複対策）
// convenience_store : 立ち止まった場所がコンビニだった。
//                     body: { place_name, latitude, longitude, arrived_at? }（座標は店舗の位置）
// ──────────────────────────────────────────────
router.post('/:ruleId/enter', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { ruleId } = req.params;
  try {
    const rule = await findOwnRule(ruleId, userId);
    if (!rule) {
      res.status(404).json({ error: 'Location rule not found' });
      return;
    }

    const existing = await pool.query<LocationPresenceRow>(
      `SELECT * FROM location_presences WHERE rule_id = $1 AND exited_at IS NULL ORDER BY entered_at DESC LIMIT 1`,
      [ruleId]
    );

    if (rule.kind === 'place') {
      if (existing.rows.length > 0) {
        res.json(existing.rows[0]);
        return;
      }

      const result = await pool.query<LocationPresenceRow>(
        `INSERT INTO location_presences (id, rule_id, owner_user_id, status, entered_at)
         VALUES (uuid_generate_v4(), $1, $2, 'inside', NOW())
         RETURNING *`,
        [ruleId, userId]
      );
      console.log(`[POST /location_rules/:ruleId/enter] rule=${ruleId} owner=${userId}`);
      res.status(201).json(result.rows[0]);
      return;
    }

    // ── コンビニ自動検出 ──
    const { place_name, latitude, longitude, arrived_at } = req.body as {
      place_name?: string;
      latitude?: number;
      longitude?: number;
      arrived_at?: string;
    };
    if (!place_name?.trim() || !isValidLatLng(latitude, longitude)) {
      res.status(400).json({ error: 'place_name, latitude, longitude are required' });
      return;
    }

    // 除外エリア（自宅など）の中の店なら対象にしない
    const exclusions = await pool.query<LocationExclusionRow>(
      `SELECT * FROM location_exclusions WHERE owner_user_id = $1`,
      [userId]
    );
    const excludedBy = exclusions.rows.find(
      (ex) => distanceMeters(ex.latitude, ex.longitude, latitude, longitude!) <= ex.radius_meters
    );
    if (excludedBy) {
      console.log(`[POST /location_rules/:ruleId/enter] Excluded by "${excludedBy.title}" rule=${ruleId}`);
      res.json({ excluded: true });
      return;
    }

    const open = existing.rows[0];
    if (open) {
      const sameStore =
        open.place_latitude !== null && open.place_longitude !== null &&
        distanceMeters(open.place_latitude, open.place_longitude, latitude, longitude!) <= SAME_STORE_METERS;
      if (sameStore) {
        res.json(open);
        return;
      }
      // 前の店の退出を取りこぼしている。別の店に移ったので前の滞在を閉じる
      await pool.query(
        `UPDATE location_presences
         SET exited_at = NOW(),
             status = CASE WHEN status IN ('inside', 'confirming') THEN 'left' ELSE status END
         WHERE id = $1`,
        [open.id]
      );
    }

    // 立ち止まった検知は遅れて届くことがあるので、端末が記録した到着時刻から数える
    const now = Date.now();
    const arrivedMs = arrived_at ? Date.parse(arrived_at) : NaN;
    const enteredAt = new Date(
      Number.isNaN(arrivedMs) ? now : Math.min(now, Math.max(arrivedMs, now - MAX_ARRIVAL_AGE_MS))
    );

    const result = await pool.query<LocationPresenceRow>(
      `INSERT INTO location_presences
         (id, rule_id, owner_user_id, status, entered_at, place_name, place_latitude, place_longitude)
       VALUES (uuid_generate_v4(), $1, $2, 'inside', $3, $4, $5, $6)
       RETURNING *`,
      [ruleId, userId, enteredAt, place_name.trim(), latitude, longitude]
    );
    console.log(`[POST /location_rules/:ruleId/enter] Store "${place_name}" rule=${ruleId} owner=${userId}`);
    res.status(201).json(result.rows[0]);
  } catch (err) {
    console.error('[POST /location_rules/:ruleId/enter] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_rules/:ruleId/exit  — 場所から出た（端末から）
// ──────────────────────────────────────────────
router.post('/:ruleId/exit', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { ruleId } = req.params;
  try {
    const result = await pool.query(
      `UPDATE location_presences
       SET exited_at = NOW(),
           status = CASE WHEN status IN ('inside', 'confirming') THEN 'left' ELSE status END
       WHERE rule_id = $1 AND owner_user_id = $2 AND exited_at IS NULL`,
      [ruleId, userId]
    );
    if ((result.rowCount ?? 0) > 0) {
      console.log(`[POST /location_rules/:ruleId/exit] rule=${ruleId} owner=${userId}`);
    }
    res.json({ ok: true });
  } catch (err) {
    console.error('[POST /location_rules/:ruleId/exit] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_rules/:ruleId/confirm  — 滞在確認への応答（端末から）
// body: { inside: boolean }
// まだ中にいれば Zap、外にいれば退出扱い
// ──────────────────────────────────────────────
router.post('/:ruleId/confirm', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { ruleId } = req.params;
  const { inside } = req.body as { inside?: boolean };

  if (typeof inside !== 'boolean') {
    res.status(400).json({ error: 'inside (boolean) is required' });
    return;
  }

  try {
    const rule = await findOwnRule(ruleId, userId);
    if (!rule) {
      res.status(404).json({ error: 'Location rule not found' });
      return;
    }

    // confirming のものだけを原子的に確定させる（応答の重複で二重Zapしないため）
    const result = await pool.query<LocationPresenceRow>(
      inside
        ? `UPDATE location_presences SET status = 'zapped'
           WHERE rule_id = $1 AND status = 'confirming'
           RETURNING *`
        : `UPDATE location_presences SET status = 'left', exited_at = NOW()
           WHERE rule_id = $1 AND status = 'confirming'
           RETURNING *`,
      [ruleId]
    );

    if (result.rows.length === 0) {
      res.json({ zapped: false });
      return;
    }

    console.log(`[POST /location_rules/:ruleId/confirm] rule=${ruleId} inside=${inside}`);
    res.json({ zapped: inside });

    // Pavlok のシーケンスは数秒かかるので、端末のバックグラウンド実行時間を
    // 使い切らないようレスポンスを返してから実行する
    if (inside) {
      void zapForStay(rule, result.rows[0]);
    }
  } catch (err) {
    console.error('[POST /location_rules/:ruleId/confirm] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

export default router;
