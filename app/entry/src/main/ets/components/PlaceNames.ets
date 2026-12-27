// Provider labels are hints. Never manufacture a translation or infer a location
// from an opaque identifier. Manual labels are handled separately by Format.
export const UNNAMED_FIX: string = '定位点（无中文地名）';
export const UNNAMED_SITE: string = '暂无中文地名';

export function cleanProviderText(raw?: string): string {
  const s = raw?.trim() ?? '';
  if (!s || /[\u0000-\u001f\ufffd\u200b-\u200f]|(?:%[0-9a-fA-F]{2}){2,}|[-+]?\d+\.\d+\s*[,， ]\s*[-+]?\d+\.\d+/.test(s)) return '';
  if (/^(?:p-(?:hw|loc|huaweimapkit)-|(?:poi|site|place|map)(?:[_:-](?:id[_:= -]*)?|id[_:= -]+)[a-z0-9_-]{8,}$|[a-f0-9-]{20,}$|https?:\/\/)/i.test(s)) return '';
  if (/^(?:[a-z]+:\/\/|(?:id|uid|poi|site|place|location|geohash|adcode)[\s_:#=-]+[a-z0-9_-]+$|[0-9a-z]{4,}[-_][0-9a-z_-]{10,}$|[0-9]{9,}$)/i.test(s)) return '';
  if (/^(?:[-+]?\d{1,3}(?:\.\d+)?[,，]\s*[-+]?\d{1,3}(?:\.\d+)?|[a-z0-9-]+(?:_[a-z0-9-]+){2,})$/i.test(s)) return '';
  return s;
}

export function chineseName(raw?: string): string {
  const s = cleanProviderText(raw);
  // Country / administrative prefixes and units alone do not make a
  // romanized road or a numeric identifier a Chinese landmark.
  const text = s.replace(/^近/, '').replace(/附近$/, '').replace(/^中国[\s,，]*/, '');
  const body = text.replace(/^(?:[\u3400-\u9fff]{1,9}?(?:自治区|特别行政区|自治州|省|市|区|县)[\s,，]*){1,5}(?=[A-Za-z0-9])/, '');
  const relevant = /(?:小区|园区|校区|景区|社区)[A-Za-z0-9]/.test(text) ? text : body;
  const meaningful = relevant.replace(/号楼|号口|号门|单元|附近|[号栋室层米弄座店站路街口门]/g, '');
  if (!/[\u3400-\u9fff]/.test(meaningful)) return '';
  if (/^(?:上海市?|我的位置|当前位置|定位点(?:（无中文(?:地名|名称)）)?|暂无中文地名|未命名(?:地点)?|未提供站名|未知)$/.test(text)) return '';
  if (/^[a-zA-Z0-9._:/=-]{16,}(?:号|号口|栋|店|附近)?$/.test(body)) return '';
  return s;
}

export function chineseAddress(raw?: string): string {
  const s = chineseName(raw);
  if (!s || /^[A-Za-z0-9 -]+(?:号|号楼|栋|室|层|座|号门)$/.test(s) || !/(路|街|巷|弄|道|里|村|镇|园|楼|栋|座|门|站|桥|广场|小区|商场|大厦|中心|校园|学校|公寓|号)/.test(s)) return '';
  return s;
}

// A search result is chosen deliberately. A readable proper name can
// distinguish two shops at one address even when the supplier has no translation.
// Do not use this permissive policy to describe a device fix.
function searchName(raw?: string): string {
  const s = cleanProviderText(raw);
  if (!s || s.length > 96 || /^(?:null|undefined|unknown|unnamed|n\/a|not available|none)$/i.test(s)) return '';
  if (!/^[A-Za-zÀ-ɏ0-9 &.'’+()/·#,:!–-]+(?:店|站|口|门)?$/.test(s) || !/[A-Za-zÀ-ɏ]/.test(s)) return '';
  if (/\d{7,}|[a-z0-9]{28,}/i.test(s) || (/^[a-z0-9]{16,}$/i.test(s) && /\d/.test(s))) return '';
  if (/(.)\1{5,}|[bcdfghjklmnpqrstvwxyz]{9,}/i.test(s)) return '';
  return s;
}

export function providerPlaceName(name?: string, address?: string): string {
  const label = chineseName(name);
  if (label) return label;
  const full = chineseAddress(address);
  const proper = searchName(name) || doorNumber(name);
  if (full && proper && !full.toLowerCase().includes(proper.toLowerCase())) return full + ' · ' + proper;
  return full || proper || UNNAMED_SITE;
}

export function providerPlaceHint(name?: string, address?: string): string {
  const title = providerPlaceName(name, address);
  const hint = addressHint(address);
  if (title === UNNAMED_SITE) return '';
  if (hint && !title.includes(hint)) return hint;
  const door = addressHint(name);
  return door && !title.includes(door) ? door : '';
}

export function samePlaceText(first: string, second: string): boolean {
  return first.replace(/\s+/g, '').toLowerCase() === second.replace(/\s+/g, '').toLowerCase();
}

// A detached route point no longer carries the source. Only change unmistakable
// legacy locator labels and IDs. Keep names that could have been typed by a user.
export function routePlaceText(raw: string): string {
  const s = cleanProviderText(raw);
  if (s.startsWith('近') && !chineseName(s)) return '定位点（无中文地名）';
  return s || '地点待核对';
}

function doorNumber(value?: string): string {
  const s = cleanProviderText(value);
  return /^(?:[A-Z]{0,3}[- ]?\d{1,4}[A-Z]?|B\d[- ]\d{1,4})(?:号(?:楼|口|门)?|栋|室|层|座)$/i.test(s) ? s : '';
}

export function addressHint(value?: string): string {
  return chineseName(value) || searchName(value) || doorNumber(value);
}
