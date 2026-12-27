function clean(value: string): string {
  return value.trim().replace(/[Ａ-Ｚａ-ｚ０-９]/g, (c: string): string =>
    String.fromCharCode(c.charCodeAt(0) - 0xFEE0)).replace(/\s+/g, '').toUpperCase();
}

export function stationBaseName(value: string): string {
  return clean(value).replace(/[（(](?:地铁站|(?:地铁)?[0-9A-Z]+号线)[）)]/g, '')
    .replace(/^地铁/, '').replace(/地铁站$/, '').replace(/站$/, '');
}

function chineseGateNumber(s: string): number {
  const digits = '零一二三四五六七八九';
  const ten = s.indexOf('十');
  if (ten < 0) return s.length === 1 ? digits.indexOf(s) : 0;
  const tens = ten === 0 ? 1 : digits.indexOf(s[0]);
  const units = ten === s.length - 1 ? 0 : digits.indexOf(s[ten + 1]);
  return tens * 10 + units;
}

/** Only an unambiguous single exit label. Station identity is checked separately. */
export function normalizeGateLabel(value: string): string {
  const label = clean(value).replace(/^(?:出口|入口|出入口)/, '')
    .replace(/(?:号(?:出入口|出口|入口|口)?|出入口|出口|入口|口)$/, '');
  if (/^[一二三四五六七八九]?十[一二三四五六七八九]?$|^[一二三四五六七八九]$/.test(label)) {
    return chineseGateNumber(label).toString() + '号口';
  }
  if (/^0*[1-9][0-9]?$/.test(label)) return Number(label).toString() + '号口';
  if (/^(?:[A-Z][0-9]{0,2}|[1-9][0-9]?[A-Z])$/.test(label)) return label + '口';
  if (/^(?:东|南|西|北|东南|西南|东北|西北)$/.test(label)) return label + '口';
  return '';
}

/** Fully qualified exit names supply station identity; a bare "4号口" on its own does not. */
export function gateAtStation(name: string, station: string): string {
  const base = stationBaseName(station);
  const compact = clean(name).replace(/[（(](?:地铁)?[0-9A-Z]+号线[）)]/g, '')
    .replace(/[（(]地铁站[）)]/g, '地铁站').replace(/^地铁/, '');
  if (!base || !compact.startsWith(base)) return '';
  let tail = compact.substring(base.length).replace(/^(?:地铁站|站)/, '');
  tail = tail.replace(/^[-·－—]/, '').replace(/^[（(]([^()（）]+)[）)]$/, '$1');
  // Without an explicit gate suffix the number might be a line rather than an exit.
  if (!/(?:口|门)$/.test(tail)) return '';
  return normalizeGateLabel(tail);
}
