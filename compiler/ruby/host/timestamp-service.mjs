// Date.now has millisecond precision; the wire preserves a finer provider's nanos.
export function createTimestampService(){
  return {
    // begin operation now
    now(){const ms=Date.now(),seconds=Math.floor(ms/1000);return {ok:{seconds:BigInt(seconds),nanoseconds:(ms-seconds*1000)*1000000}};},
    // end operation now
    // begin operation local-offset
    'local-offset'(seconds){const date=new Date(Number(seconds)*1000);if(!Number.isFinite(date.getTime()))return {err:'time outside host timezone range'};return {ok:0-date.getTimezoneOffset()*60};},
    // end operation local-offset
    // begin operation local-epoch
    'local-epoch'(year,month,day,hour,minute,second){
      const date=new Date(0);
      date.setFullYear(year,month-1,day);
      date.setHours(hour,minute,second,0);
      const milliseconds=date.getTime();
      if(!Number.isFinite(milliseconds))return {err:'time outside host timezone range'};
      return {ok:BigInt(milliseconds/1000)};
    },
    // end operation local-epoch
    // begin operation local-dst
    'local-dst'(seconds){const date=new Date(Number(seconds)*1000);if(!Number.isFinite(date.getTime()))return {err:'time outside host timezone range'};const year=date.getFullYear(),winter=new Date(0),summer=new Date(0);winter.setFullYear(year,0,1);summer.setFullYear(year,6,1);return {ok:date.getTimezoneOffset()<Math.max(winter.getTimezoneOffset(),summer.getTimezoneOffset())?1:0};},
    // end operation local-dst
  };
}
