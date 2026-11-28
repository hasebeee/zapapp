import cron from 'node-cron';
import pool from '../db';
import { sendPush } from '../push';
import { DeviceRow, LocationPresenceRow, TaskRow } from '../types';
import { STORE_CONFIRM_RADIUS_METERS } from '../geo';
import { placeLabel } from '../routes/locationRules';

// ──────────────────────────────────────────────
// ジョブ1：scheduled → readyToZap（毎分）
// dueAt を過ぎた scheduled タスクを readyToZap に更新し、Controllerに通知
// ──────────────────────────────────────────────
async function activateScheduledTasks(): Promise<void> {
  try {
    const result = await pool.query<TaskRow>(
      `UPDATE tasks
       SET status = 'readyToZap'
       WHERE status = 'scheduled' AND due_at <= NOW()
       RETURNING *`
    );

    if (!result.rowCount || result.rowCount === 0) return;

    console.log(`[cron] Activated ${result.rowCount} task(s) to readyToZap`);

    for (const task of result.rows) {
      if (!task.controller_user_id) continue;

      try {
        const devicesResult = await pool.query<DeviceRow>(
          `SELECT * FROM devices WHERE user_id = $1`,
          [task.controller_user_id]
        );

        const pushPromises = devicesResult.rows.map((device) =>
          sendPush(
            device,
            {
              title: '⚡ Zapできます！',
              body: `「${task.title}」の締切が来ました。Zapしましょう！`,
            },
            { taskId: task.id, type: 'ready_to_zap' }
          ).catch((err) => {
            console.error(`[cron] Push failed for device ${device.id}:`, err);
          })
        );

        await Promise.all(pushPromises);
        console.log(`[cron] Notified controller=${task.controller_user_id} for task=${task.id}`);
      } catch (err) {
        console.error(`[cron] Push error for task=${task.id}:`, err);
      }
    }
  } catch (err) {
    console.error('[cron] activateScheduledTasks error:', err);
  }
}

// ──────────────────────────────────────────────
// ジョブ2：ACK期限切れ処理（毎分）
// waitingAck かつ ackDeadlineAt 超過 かつ acknowledged でないzap_requestを expired に
// 対応するタスクを readyToReZap に更新し、Controllerに通知
// ──────────────────────────────────────────────
async function expireAckDeadlines(): Promise<void> {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    const expiredResult = await client.query<{ id: string; task_id: string }>(
      `UPDATE zap_requests
       SET status = 'expired'
       WHERE status IN ('created', 'executed')
         AND ack_deadline_at < NOW()
         AND task_id IN (
           SELECT id FROM tasks WHERE status = 'waitingAck'
         )
       RETURNING id, task_id`
    );

    if (!expiredResult.rowCount || expiredResult.rowCount === 0) {
      await client.query('COMMIT');
      return;
    }

    console.log(`[cron] Expired ${expiredResult.rowCount} zap_request(s)`);

    const taskIds = [...new Set(expiredResult.rows.map((r) => r.task_id))];

    const updatedTasks = await client.query<TaskRow>(
      `UPDATE tasks
       SET status = 'readyToReZap'
       WHERE id = ANY($1) AND status = 'waitingAck'
       RETURNING *`,
      [taskIds]
    );

    console.log(`[cron] Updated ${taskIds.length} task(s) to readyToReZap`);

    await client.query('COMMIT');

    for (const task of updatedTasks.rows) {
      if (!task.controller_user_id) continue;

      try {
        const devicesResult = await pool.query<DeviceRow>(
          `SELECT * FROM devices WHERE user_id = $1`,
          [task.controller_user_id]
        );

        const pushPromises = devicesResult.rows.map((device) =>
          sendPush(
            device,
            {
              title: '⚡ 再Zapできます！',
              body: `「${task.title}」の受領期限が切れました。再度Zapしましょう！`,
            },
            { taskId: task.id, type: 'ready_to_rezap' }
          ).catch((err) => {
            console.error(`[cron] Push failed for device ${device.id}:`, err);
          })
        );

        await Promise.all(pushPromises);
        console.log(`[cron] Notified controller=${task.controller_user_id} for re-zap task=${task.id}`);
      } catch (err) {
        console.error(`[cron] Push error for task=${task.id}:`, err);
      }
    }
  } catch (err) {
    await client.query('ROLLBACK');
    console.error('[cron] expireAckDeadlines error:', err);
  } finally {
    client.release();
  }
}

// ──────────────────────────────────────────────
// ジョブ3：締切前リマインダー通知（毎分）
// reminder_minutes前になったらオーナーに通知（1回のみ）
// ──────────────────────────────────────────────
async function sendReminderNotifications(): Promise<void> {
  try {
    const result = await pool.query<TaskRow>(
      `UPDATE tasks
       SET reminder_sent_at = NOW()
       WHERE status = 'scheduled'
         AND reminder_minutes > 0
         AND reminder_sent_at IS NULL
         AND due_at > NOW()
         AND due_at <= NOW() + (reminder_minutes * interval '1 minute')
       RETURNING *`
    );

    if (!result.rowCount || result.rowCount === 0) return;

    console.log(`[cron] Sending reminders for ${result.rowCount} task(s)`);

    for (const task of result.rows) {
      try {
        const devicesResult = await pool.query<DeviceRow>(
          `SELECT * FROM devices WHERE user_id = $1`,
          [task.owner_user_id]
        );

        const pushPromises = devicesResult.rows.map((device) =>
          sendPush(
            device,
            {
              title: '⏰ もうすぐ締切です！',
              body: `「${task.title}」の締切まで ${task.reminder_minutes} 分を切りました。`,
            },
            { taskId: task.id, type: 'reminder' }
          ).catch((err) => {
            console.error(`[cron] Reminder push failed for device ${device.id}:`, err);
          })
        );

        await Promise.all(pushPromises);
        console.log(`[cron] Reminder sent to owner=${task.owner_user_id} for task=${task.id}`);
      } catch (err) {
        console.error(`[cron] Reminder push error for task=${task.id}:`, err);
      }
    }
  } catch (err) {
    console.error('[cron] sendReminderNotifications error:', err);
  }
}

// ──────────────────────────────────────────────
// 滞在時間をカウントしてよい滞在と、カウントの起点。
// 一時停止中の本人の滞在は対象外にし、停止が明けた後は停止明けの時刻から数え直す
// ──────────────────────────────────────────────
const COUNTABLE_PRESENCES = `
  countable AS (
    SELECT p.id,
           GREATEST(p.entered_at, COALESCE(
             (SELECT MAX(lp.ends_at) FROM location_pause_requests lp
               WHERE lp.owner_user_id = p.owner_user_id AND lp.status = 'used' AND lp.ends_at <= NOW()),
             p.entered_at)) AS counted_from
    FROM location_presences p
    WHERE p.status = 'inside'
      AND NOT EXISTS (
        SELECT 1 FROM location_pause_requests lp
        WHERE lp.owner_user_id = p.owner_user_id AND lp.status = 'used'
          AND lp.starts_at <= NOW() AND lp.ends_at > NOW()
      )
  )`;

// ──────────────────────────────────────────────
// ジョブ4：Zap前の予告通知（毎分）
// 「Zapの何分前に通知」を設定している場所で、その時刻になった滞在に予告を送る
// ──────────────────────────────────────────────
async function sendStayWarnings(): Promise<void> {
  try {
    const result = await pool.query<LocationPresenceRow & { title: string; dwell_minutes: number; counted_from: Date }>(
      `WITH ${COUNTABLE_PRESENCES}
       UPDATE location_presences p
       SET warned_at = NOW()
       FROM countable c, location_rules r
       WHERE p.id = c.id
         AND p.rule_id = r.id
         AND p.warned_at IS NULL
         AND r.notify_before_minutes > 0
         AND c.counted_from + (r.dwell_minutes - r.notify_before_minutes) * INTERVAL '1 minute' <= NOW()
       RETURNING p.*, r.title, r.dwell_minutes, c.counted_from`
    );

    for (const presence of result.rows) {
      // 到着の検知が遅れて届いた場合などは、予告の時刻を過ぎていることがあるので実際の残り時間を出す
      const zapAt = presence.counted_from.getTime() + presence.dwell_minutes * 60 * 1000;
      const remainingMinutes = Math.ceil((zapAt - Date.now()) / 60000);
      if (remainingMinutes <= 0) continue;

      try {
        const devicesResult = await pool.query<DeviceRow>(
          `SELECT * FROM devices WHERE user_id = $1`,
          [presence.owner_user_id]
        );
        await Promise.all(
          devicesResult.rows.map((device) =>
            sendPush(
              device,
              {
                title: `⏰ あと${remainingMinutes}分でZapされます`,
                body: `「${placeLabel(presence, presence)}」に滞在中です。離れればZapされません`,
              },
              { ruleId: presence.rule_id, type: 'location_warning' }
            ).catch((err) => {
              console.error(`[cron] Location warning push failed for device ${device.id}:`, err);
            })
          )
        );
      } catch (err) {
        console.error(`[cron] Location warning push error for presence=${presence.id}:`, err);
      }
    }
  } catch (err) {
    console.error('[cron] sendStayWarnings error:', err);
  }
}

// ──────────────────────────────────────────────
// ジョブ5：場所の滞在確認（毎分）
// 滞在時間に到達した inside を confirming にし、端末に現在地の確認を依頼する。
// 端末から /location_rules/:id/confirm で「まだ中にいる」と返ってきたらZapする
// ──────────────────────────────────────────────
async function requestStayConfirmations(): Promise<void> {
  try {
    const result = await pool.query<LocationPresenceRow & { title: string; dwell_minutes: number }>(
      `WITH ${COUNTABLE_PRESENCES}
       UPDATE location_presences p
       SET status = 'confirming', check_sent_at = NOW()
       FROM countable c, location_rules r
       WHERE p.id = c.id
         AND p.rule_id = r.id
         AND c.counted_from + r.dwell_minutes * INTERVAL '1 minute' <= NOW()
       RETURNING p.*, r.title, r.dwell_minutes`
    );

    if (!result.rowCount || result.rowCount === 0) return;

    console.log(`[cron] Requesting stay confirmation for ${result.rowCount} presence(s)`);

    for (const presence of result.rows) {
      // コンビニ自動検出はジオフェンスを持たないので、判定に使う店舗の位置を端末に渡す
      const data: Record<string, string> = { ruleId: presence.rule_id, type: 'location_check' };
      if (presence.place_latitude !== null && presence.place_longitude !== null) {
        data.placeLatitude = String(presence.place_latitude);
        data.placeLongitude = String(presence.place_longitude);
        data.placeRadius = String(STORE_CONFIRM_RADIUS_METERS);
      }

      try {
        // 位置の確認ができるのは iOS アプリのみ
        const devicesResult = await pool.query<DeviceRow>(
          `SELECT * FROM devices WHERE user_id = $1 AND platform = 'ios'`,
          [presence.owner_user_id]
        );

        await Promise.all(
          devicesResult.rows.map((device) =>
            sendPush(
              device,
              {
                title: `📍 「${placeLabel(presence, presence)}」に${presence.dwell_minutes}分滞在しています`,
                body: 'まだその場所にいる場合はZapされます',
              },
              data,
              { contentAvailable: true }
            ).catch((err) => {
              console.error(`[cron] Location check push failed for device ${device.id}:`, err);
            })
          )
        );
      } catch (err) {
        console.error(`[cron] Location check push error for presence=${presence.id}:`, err);
      }
    }
  } catch (err) {
    console.error('[cron] requestStayConfirmations error:', err);
  }
}

// ──────────────────────────────────────────────
// ジョブ6：滞在確認のタイムアウト（毎分）
// 確認に3分応答がなければ（電源オフ・機内モードなど）離れた扱いにする
// ──────────────────────────────────────────────
async function expireStayConfirmations(): Promise<void> {
  try {
    const result = await pool.query(
      `UPDATE location_presences
       SET status = 'unconfirmed', exited_at = NOW()
       WHERE status = 'confirming' AND check_sent_at <= NOW() - INTERVAL '3 minutes'`
    );
    if (result.rowCount && result.rowCount > 0) {
      console.log(`[cron] ${result.rowCount} stay confirmation(s) timed out, treated as left`);
    }
  } catch (err) {
    console.error('[cron] expireStayConfirmations error:', err);
  }
}

// ──────────────────────────────────────────────
// ジョブ7：終わった滞在の記録を削除（毎分）
// 訪れた店舗の履歴を溜めないよう、退出から7日経ったものは消す
// ──────────────────────────────────────────────
async function purgeOldPresences(): Promise<void> {
  try {
    await pool.query(
      `DELETE FROM location_presences WHERE exited_at < NOW() - INTERVAL '7 days'`
    );
  } catch (err) {
    console.error('[cron] purgeOldPresences error:', err);
  }
}

// ──────────────────────────────────────────────
// ジョブ8：一時停止の申請の期限切れ（毎分）
// 監視者が24時間対応しなかった申請と、有効期限が切れたパスワードを無効にする
// ──────────────────────────────────────────────
async function expirePauseRequests(): Promise<void> {
  try {
    await pool.query(
      `UPDATE location_pause_requests
       SET status = 'expired'
       WHERE (status = 'pending' AND created_at <= NOW() - INTERVAL '24 hours')
          OR (status = 'issued' AND code_expires_at <= NOW())`
    );
  } catch (err) {
    console.error('[cron] expirePauseRequests error:', err);
  }
}

// ──────────────────────────────────────────────
// cronジョブ起動
// ──────────────────────────────────────────────
export function startCronJobs(): void {
  cron.schedule('* * * * *', async () => {
    await activateScheduledTasks();
    await expireAckDeadlines();
    await sendReminderNotifications();
    await expireStayConfirmations();
    await sendStayWarnings();
    await requestStayConfirmations();
    await purgeOldPresences();
    await expirePauseRequests();
  });

  console.log('[cron] Cron jobs started');
}
