import { Router, Response } from 'express';
import pool from '../db';
import { AuthRequest, LocationExclusionRow } from '../types';

const router = Router();

const MAX_EXCLUSIONS_PER_USER = 20;

// ──────────────────────────────────────────────
// GET /location_exclusions  — 除外エリア一覧（自宅など）
// ──────────────────────────────────────────────
router.get('/', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  try {
    const result = await pool.query<LocationExclusionRow>(
      `SELECT * FROM location_exclusions WHERE owner_user_id = $1 ORDER BY created_at DESC`,
      [userId]
    );
    res.json(result.rows);
  } catch (err) {
    console.error('[GET /location_exclusions] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// POST /location_exclusions  — 除外エリア作成
// ──────────────────────────────────────────────
router.post('/', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { title, latitude, longitude, radius_meters } = req.body as {
    title?: string;
    latitude?: number;
    longitude?: number;
    radius_meters?: number;
  };

  if (
    !title?.trim() ||
    typeof latitude !== 'number' || latitude < -90 || latitude > 90 ||
    typeof longitude !== 'number' || longitude < -180 || longitude > 180 ||
    !Number.isInteger(radius_meters) || radius_meters! < 50 || radius_meters! > 1000
  ) {
    res.status(400).json({ error: 'title, latitude, longitude, radius_meters (50-1000) are required' });
    return;
  }

  try {
    const countResult = await pool.query<{ count: string }>(
      `SELECT COUNT(*) FROM location_exclusions WHERE owner_user_id = $1`,
      [userId]
    );
    if (parseInt(countResult.rows[0].count, 10) >= MAX_EXCLUSIONS_PER_USER) {
      res.status(409).json({ error: `除外エリアは${MAX_EXCLUSIONS_PER_USER}か所まで登録できます` });
      return;
    }

    const result = await pool.query<LocationExclusionRow>(
      `INSERT INTO location_exclusions (id, owner_user_id, title, latitude, longitude, radius_meters, created_at)
       VALUES (uuid_generate_v4(), $1, $2, $3, $4, $5, NOW())
       RETURNING *`,
      [userId, title.trim(), latitude, longitude, radius_meters]
    );
    res.status(201).json(result.rows[0]);
  } catch (err) {
    console.error('[POST /location_exclusions] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// ──────────────────────────────────────────────
// DELETE /location_exclusions/:exclusionId  — 除外エリア削除
// ──────────────────────────────────────────────
router.delete('/:exclusionId', async (req: AuthRequest, res: Response): Promise<void> => {
  const { userId } = req.user!;
  const { exclusionId } = req.params;
  try {
    const result = await pool.query(
      `DELETE FROM location_exclusions WHERE id = $1 AND owner_user_id = $2`,
      [exclusionId, userId]
    );
    if (result.rowCount === 0) {
      res.status(404).json({ error: 'Location exclusion not found' });
      return;
    }
    res.status(204).send();
  } catch (err) {
    console.error('[DELETE /location_exclusions/:exclusionId] Error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

export default router;
