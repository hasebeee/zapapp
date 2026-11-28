import { Request } from 'express';

// ──────────────────────────────────────────────
// Auth
// ──────────────────────────────────────────────
export interface AuthUser {
  userId: string;
  email: string;
}

export interface AuthRequest extends Request {
  user?: AuthUser;
}

// ──────────────────────────────────────────────
// DB Row types
// ──────────────────────────────────────────────
export interface UserRow {
  id: string;
  email: string;
  display_name: string;
  created_at: Date;
  last_login_at: Date;
  pavlok_peripheral_id: string | null;
  pavlok_token: string | null;
}

export interface DeviceRow {
  id: string;
  user_id: string;
  platform: 'ios' | 'android';
  push_token: string;
  environment: 'production' | 'sandbox';
  created_at: Date;
  last_seen_at: Date;
}

export type RelationshipStatus = 'active' | 'blocked';

export interface RelationshipRow {
  id: string;
  owner_user_id: string;
  controller_user_id: string;
  status: RelationshipStatus;
  created_at: Date;
  blocked_at: Date | null;
  blocked_by_user_id: string | null;
}

export type InviteStatus = 'pending' | 'accepted' | 'expired' | 'revoked';

export interface InviteRow {
  id: string;
  owner_user_id: string;
  invitee_email: string;
  token: string;
  status: InviteStatus;
  expires_at: Date;
  created_at: Date;
  accepted_at: Date | null;
}

export type TaskStatus =
  | 'scheduled'
  | 'readyToZap'
  | 'waitingAck'
  | 'readyToReZap'
  | 'closed';

export interface TaskRow {
  id: string;
  owner_user_id: string;
  controller_user_id: string | null;
  title: string;
  zap_criteria: string | null;
  due_at: Date;
  created_at: Date;
  closed_at: Date | null;
  status: TaskStatus;
  reminder_minutes: number;
  reminder_sent_at: Date | null;
}

export type ZapRequestStatus =
  | 'created'
  | 'executed'
  | 'not_started'
  | 'acknowledged'
  | 'expired';

export type ZapErrorCode =
  | 'BLE_NOT_CONNECTED'
  | 'BLE_TIMEOUT'
  | 'PUSH_NOT_DELIVERED'
  | 'DEVICE_OFFLINE'
  | 'UNKNOWN';

export interface ZapRequestRow {
  id: string;
  task_id: string;
  owner_user_id: string;
  controller_user_id: string;
  created_at: Date;
  ack_deadline_at: Date;
  status: ZapRequestStatus;
  attempted_zaps: number;
  succeeded_zaps: number;
  last_error_code: ZapErrorCode | null;
  last_error_message: string | null;
}

export interface GiftRow {
  id: string;
  owner_user_id: string;
  controller_user_id: string;
  message: string;
  status: 'pending' | 'used';
  created_at: Date;
  used_at: Date | null;
  task_id: string | null;
}

export interface AckEventRow {
  id: string;
  zap_request_id: string;
  owner_user_id: string;
  created_at: Date;
}

export interface PackageItemRow {
  id: string;
  package_id: string;
  title: string;
  zap_criteria: string | null;
  sort_order: number;
  created_at: Date;
}

export interface PackageRow {
  id: string;
  owner_user_id: string;
  controller_user_id: string | null;
  title: string;
  time_of_day: string;
  reminder_minutes: number;
  created_at: Date;
}

export interface PackageWithItems extends PackageRow {
  items: PackageItemRow[];
}

export interface PendingJudgmentTaskRow extends TaskRow {
  owner_display_name: string;
}

export type LocationRuleKind = 'place' | 'convenience_store';

export interface LocationRuleRow {
  id: string;
  owner_user_id: string;
  kind: LocationRuleKind;
  title: string;
  /** kind = 'place' のみ。convenience_store は null */
  latitude: number | null;
  longitude: number | null;
  radius_meters: number | null;
  dwell_minutes: number;
  /** Zapの何分前に予告通知するか（0 = 通知しない） */
  notify_before_minutes: number;
  created_at: Date;
}

export type LocationPresenceStatus =
  | 'inside'
  | 'confirming'
  | 'zapped'
  | 'left'
  | 'unconfirmed';

export interface LocationPresenceRow {
  id: string;
  rule_id: string;
  owner_user_id: string;
  status: LocationPresenceStatus;
  entered_at: Date;
  check_sent_at: Date | null;
  exited_at: Date | null;
  /** コンビニ自動検出の滞在のみ：検出した店舗 */
  place_name: string | null;
  place_latitude: number | null;
  place_longitude: number | null;
  warned_at: Date | null;
}

export interface LocationExclusionRow {
  id: string;
  owner_user_id: string;
  title: string;
  latitude: number;
  longitude: number;
  radius_meters: number;
  created_at: Date;
}

export type LocationPauseStatus =
  | 'pending'
  | 'issued'
  | 'used'
  | 'denied'
  | 'cancelled'
  | 'expired';

export interface LocationPauseRequestRow {
  id: string;
  owner_user_id: string;
  controller_user_id: string;
  duration_minutes: number;
  reason: string | null;
  status: LocationPauseStatus;
  /** 監視者にだけ返す。本人向けのレスポンスには含めない */
  code: string | null;
  code_expires_at: Date | null;
  failed_attempts: number;
  created_at: Date;
  responded_at: Date | null;
  starts_at: Date | null;
  ends_at: Date | null;
}
