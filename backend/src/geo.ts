/**
 * コンビニ自動検出で「店にいる」とみなす距離。
 * iOS のジオフェンスより狭く、Zap直前の位置確認で端末側がこの距離で判定する
 */
export const STORE_CONFIRM_RADIUS_METERS = 40;

/** 2点間の距離（メートル）。ハバーサイン公式 */
export function distanceMeters(lat1: number, lng1: number, lat2: number, lng2: number): number {
  const R = 6371000;
  const toRad = (deg: number) => (deg * Math.PI) / 180;
  const dLat = toRad(lat2 - lat1);
  const dLng = toRad(lng2 - lng1);
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLng / 2) ** 2;
  return 2 * R * Math.asin(Math.sqrt(a));
}
