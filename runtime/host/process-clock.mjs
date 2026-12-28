// A binding may supply the same pair of millisecond clocks in tests. Never
// substitute wall time for performance.now(), even when its resolution is low.
const pack = number => {
  const data = new Uint8Array(8);
  new DataView(data.buffer).setFloat64(0, number, true);
  return {ok: data};
};
const unpack = data => new DataView(data.buffer, data.byteOffset, 8).getFloat64(0, true);
function integer(number) {
  if (!Number.isFinite(number)) return {err: "non-finite Float"};
  const value = BigInt(Math.trunc(number));
  return BigInt.asIntN(61, value) === value ? {ok: value} : {err: "integer out of range"};
}

// CRuby's dtoa (mode 3) treats the uncertainty interval around a half as
// a tie when generating up to 14 significant digits. For example, the
// binary64 nearest 0.00125 is slightly above the decimal halfway point,
// but Ruby prints 0.0012 at four places. Work in normalized decimal digits
// to keep that tolerance independent of the unit of the clock.
function decimalTie(value, places) {
  if (!value) return false;
  const power = Number(value.toExponential().split("e")[1]);
  const count = power + places + 1;
  if (count < 1 || count > 14) return false;
  const scale = Math.abs(power);
  let digit = Math.abs(value);
  if (power < 0) digit *= 10 ** (scale % 16);
  else digit /= 10 ** scale;
  let operations = 2;
  for (let n = scale >> 4, factor = 1e16; n; n >>= 1, factor *= factor) {
    if (n & 1) {
      digit *= factor;
      operations++;
    }
  }
  const tolerance = (operations * digit + 7) * Number.EPSILON * 10 ** (count - 1);
  for (let i = 1; i < count; i++) digit = (digit % 1) * 10;
  return Math.abs(digit % 1 - 0.5) <= tolerance;
}

// Number#toFixed has different tie handling and switches to exponent
// notation for large values. Scale the exact significand before rounding.
function fixed(data, precision, width, flags) {
  if (precision > 1024 || width > 1024) return {err: "fixed field exceeds budget"};
  const bits = new DataView(data.buffer, data.byteOffset, 8).getBigUint64(0, true);
  const exponent = Number((bits >> 52n) & 2047n);
  const prefix = (bits >> 63n) && !Number.isNaN(unpack(data)) ? "-" : flags & 2 ? "+" : flags & 4 ? " " : "";
  let body;
  if (exponent === 2047) {
    body = Number.isNaN(unpack(data)) ? "NaN" : "Inf";
    flags &= ~8;
  } else {
    const hidden = 1n << 52n;
    const mantissa = (bits & (hidden - 1n)) + (exponent ? hidden : 0n);
    const shift = BigInt(Math.max(1, exponent) - 1075 + precision);
    const numerator = (mantissa * 5n ** BigInt(precision)) << (shift > 0n ? shift : 0n);
    const divisor = 1n << (shift < 0n ? -shift : 0n);
    let rounded = numerator / divisor;
    const remainder = (numerator % divisor) * 2n;
    const tie = remainder === divisor || (remainder !== 0n && decimalTie(unpack(data), precision));
    if (tie ? rounded & 1n : remainder > divisor) rounded++;
    const digits = String(rounded).padStart(precision + 1, "0");
    body = precision ? digits.slice(0, -precision) + "." + digits.slice(-precision) : digits + (flags & 16 ? "." : "");
  }
  if (flags & 1) return {ok: (prefix + body).padEnd(width)};
  if (flags & 8) return {ok: prefix + body.padStart(width - prefix.length, "0")};
  return {ok: (prefix + body).padStart(width)};
}

function display(data) {
  const value = unpack(data);
  if (!Number.isFinite(value)) return {ok: String(value)};
  if (Object.is(value, -0)) return {ok: "-0.0"};
  const [digits, exp] = value.toExponential().split("e");
  const decimal = s => s.includes(".") ? s : s + ".0";
  if (Number(exp) < -4 || Number(exp) >= 15 && Number.isInteger(value)) {
    return {ok: decimal(digits) + "e" + exp[0] + exp.slice(1).padStart(2, "0")};
  }
  return {ok: decimal(String(value))};
}

// The timestamp adapter has already checked both bounds. Use the same
// civil calendar as Time#__fields, including dates before the epoch.
function calendar(seconds, offset, format, months) {
  const zone = Number(offset);
  const local = Number(seconds) + zone;
  const days = Math.floor(local / 86400);
  const time = local - days * 86400;
  const era = Math.floor((days + 719468) / 146097);
  const doe = days + 719468 - era * 146097;
  const yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365);
  const doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100));
  const mp = Math.floor((5 * doy + 2) / 153);
  const month = mp < 10 ? mp + 3 : mp - 9;
  const year = yoe + era * 400 + (month <= 2 ? 1 : 0);
  const digits = value => String(Math.floor(value)).padStart(2, "0");
  const name = months.slice(3 * (month - 1), 3 * month);
  const fields = {
    "%": "%", Y: String(year).padStart(4, "0"), m: digits(month), b: name, h: name,
    d: digits(doy - Math.floor((153 * mp + 2) / 5) + 1),
    H: digits(time / 3600), M: digits(time / 60 % 60), S: digits(time % 60),
    z: (zone < 0 ? "-" : "+") + digits(Math.abs(zone) / 3600) + digits(Math.abs(zone) / 60 % 60),
  };
  return {ok: format.replace(/%(.)/g, (_, code) => fields[code])};
}

export function createProcessClockService(clock) {
  const time = realtime => realtime ? clock ? clock.realtime() : Date.now()
                                 : clock ? clock.monotonic() : performance.now();
  return {
    seconds(realtime, scale) {
      const ms = time(realtime);
      return pack(scale === 1 ? ms / 1000 : ms * (scale / 1000));
    },
    ticks(realtime, scale) {
      return integer(Math.floor(time(realtime) * (scale / 1000)));
    },
    calculate(op, left, right) {
      const a = unpack(left), b = unpack(right);
      switch (op) {
        case "+": return pack(a + b);
        case "-": return pack(a - b);
        case "*": return pack(a * b);
        case "/": return pack(a / b);
        default: return {err: "unknown arithmetic operator"};
      }
    },
    compare(op, left, right) {
      const a = unpack(left), b = unpack(right);
      switch (op) {
        case "<": return {ok: a < b};
        case ">": return {ok: a > b};
        case "<=": return {ok: a <= b};
        case ">=": return {ok: a >= b};
        case "==": return {ok: a === b};
        case "!=": return {ok: a !== b};
        default: return {err: "unknown comparison"};
      }
    },
    integer(data) { return integer(unpack(data)); },
    fixed, display, calendar,
  };
}
