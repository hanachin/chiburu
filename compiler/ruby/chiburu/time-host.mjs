// The only Time operations that depend on the environment: clock and local zone.
export const timeNow = () => Date.now();
export function timeLocalEpoch(year,month,day,hour,minute,second) {
  const date=new Date(0);
  date.setFullYear(year,month-1,day); date.setHours(hour,minute,second,0);
  return date.getTime()/1000;
}
export const timeLocalOffset = seconds => -new Date(seconds*1000).getTimezoneOffset()*60;
export function timeLocalDst(seconds) {
  const date=new Date(seconds*1000),year=date.getFullYear();
  const winter=new Date(0),summer=new Date(0);
  winter.setFullYear(year,0,1);summer.setFullYear(year,6,1);
  return date.getTimezoneOffset()<Math.max(winter.getTimezoneOffset(),summer.getTimezoneOffset()) ? 1 : 0;
}
