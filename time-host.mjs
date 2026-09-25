// Portable Web-standard clock/calendar adapter. Local time follows the host zone.
export const timeHost = {
  now: () => Date.now(),
  local_epoch(year, month, day, hour, minute, second) {
    const d = new Date(0);
    d.setFullYear(year, month - 1, day);
    d.setHours(hour, minute, second, 0);
    return d.getTime() / 1000;
  },
  local_offset(seconds) { return -new Date(seconds * 1000).getTimezoneOffset() * 60; },
  local_dst(seconds) {
    const d = new Date(seconds * 1000), year = d.getFullYear();
    const winter = new Date(0), summer = new Date(0);
    winter.setFullYear(year, 0, 1); summer.setFullYear(year, 6, 1);
    return d.getTimezoneOffset() < Math.max(winter.getTimezoneOffset(), summer.getTimezoneOffset()) ? 1 : 0;
  }
};
