// Arrivals outside Taipei and the railway's delays, for everyone from one free TDX account.
// A phone asks only while somebody waits at a stop. What was asked is kept for a while and given to all who
// ask the same, and a month's calls are counted: once they are spent, phones are back on their timetables.
// Nothing about who asked is read or kept.

export const TDX = 'https://tdx.transportdata.tw';

/// The app's name for a city's data, and TDX's.
const CITIES: Record<string, string> = {
  txg: 'City/Taichung', khh: 'City/Kaohsiung', tyn: 'City/Taoyuan', kel: 'City/Keelung', tnn: 'City/Tainan', hsz: 'City/Hsinchu',
  hsq: 'City/HsinchuCounty', mia: 'City/MiaoliCounty', cha: 'City/ChanghuaCounty', nan: 'City/NantouCounty', yun: 'City/YunlinCounty',
  cyq: 'City/ChiayiCounty', cyi: 'City/Chiayi', pif: 'City/PingtungCounty', ila: 'City/YilanCounty', hua: 'City/HualienCounty',
  ttt: 'City/TaitungCounty', thb: 'InterCity',
};

export type Question = { key: string; path: string; ttl: number; read: (rows: Record<string, unknown>[]) => unknown[] };

/// `?city=txg&stop=臺中車站` or `?rail=tra`. Null when it is neither.
export function question(url: URL): Question | null {
  if (url.searchParams.get('rail') === 'tra') {
    return {
      key: 'rail:tra', ttl: 120, read: trains,
      path: '/api/basic/v3/Rail/TRA/TrainLiveBoard?$select=TrainNo,StationID,TrainStationStatus,DelayTime,UpdateTime&$format=JSON',
    };
  }
  const city = url.searchParams.get('city') ?? '', stop = (url.searchParams.get('stop') ?? '').normalize('NFC').trim();
  if (!Object.hasOwn(CITIES, city) || stop.length === 0 || stop.length > 40 || !/^[\p{L}\p{N}\p{P}\p{S} ]+$/u.test(stop)) return null;
  const filter = encodeURIComponent(`StopName/Zh_tw eq '${stop.replaceAll("'", "''")}'`);
  return {
    key: `bus:${city}:${stop}`, ttl: 45, read: arrivals,
    path: `/api/basic/v2/Bus/EstimatedTimeOfArrival/${CITIES[city]}?$filter=${filter}&$select=RouteUID,SubRouteUID,Direction,StopSequence,EstimateTime,StopStatus,NextBusTime,SrcUpdateTime,UpdateTime&$top=400&$format=JSON`,
  };
}

const text = (value: unknown) => typeof value === 'string' ? value.slice(0, 40) : '';

/// [route, variant, direction, place along it or 0, seconds or a status as Taipei's own feed writes it, when it was said].
export function arrivals(rows: Record<string, unknown>[]): unknown[] {
  return rows.flatMap((row) => {
    const route = text(row.RouteUID), status = Number(row.StopStatus ?? 0), seconds = row.EstimateTime;
    if (!route || ![0, 1].includes(Number(row.Direction))) return [];
    // 1 not yet left, 2 not stopping, 3 the last has gone, 4 no service today. One that has not left may have a time all the same.
    let value = typeof seconds === 'number' && seconds >= 0 && seconds < 86_400 && status <= 1 ? Math.round(seconds) : status >= 1 && status <= 4 ? -status : null;
    const said = clock(row.SrcUpdateTime ?? row.DataTime ?? row.UpdateTime);
    // Taichung, Kaohsiung and Taoyuan also say when the next one, not yet on the road, comes to this very stop.
    const next = value === -1 && said > 0 ? clock(row.NextBusTime) - said : 0;
    if (next > 0 && next < 86_400) value = next;
    if (value === null) return [];
    return [[route, text(row.SubRouteUID) || route, Number(row.Direction), Number(row.StopSequence) || 0, value, said]];
  });
}

/// [train, station, 0 coming in 1 standing 2 left, minutes late, when it was said].
export function trains(rows: Record<string, unknown>[]): unknown[] {
  return rows.flatMap((row) => {
    const train = text(row.TrainNo), late = Number(row.DelayTime);
    if (!/^\d{1,5}$/.test(train) || !Number.isFinite(late) || late < 0 || late > 1_440) return [];
    return [[train, text(row.StationID), Number(row.TrainStationStatus) || 0, Math.round(late), clock(row.UpdateTime)]];
  });
}

function clock(value: unknown): number {
  const at = Date.parse(text(value));
  return Number.isFinite(at) ? Math.floor(at / 1000) : 0;
}

export type Kept = { body: unknown[] | null; at: number };
/// The shared memory. `take` settles in one step whether a kept answer will do, or this caller is to ask TDX.
export type Store = {
  take(key: string, ttl: number): Promise<{ state: 'fresh' | 'busy' | 'spent' | 'go' } & Kept>;
  keep(key: string, body: unknown[], units: number): Promise<void>;
  token(): Promise<string | null>;
  keepToken(token: string, seconds: number): Promise<void>;
};

/// Kept in the token's place while TDX refuses the account, which it does from 105 % of the month's points on.
const REFUSED = 'refused', REFUSED_FOR = 900;

/// An answer this old says nothing about a bus any more.
const STALE = 120;
/// TDX counts calls and bytes: fifteen hundred calls cost as much as 150 MB.
const BYTES_PER_CALL = 100_000;

export async function answer(ask: Question, store: Store, account: { id: string; secret: string }, get: typeof fetch = fetch, now = () => Date.now() / 1000):
  Promise<{ status: number; body: Record<string, unknown> }> {
  // A refused account is left alone for a while: no call is counted for it, and phones are told to wait, not to try again.
  let token = await store.token();
  if (token === REFUSED) return { status: 503, body: { error: 'spent' } };
  const taken = await store.take(ask.key, ask.ttl);
  const kept = (state: string) =>
    taken.body && now() - taken.at <= Math.max(STALE, ask.ttl + 60) ? { status: 200, body: { at: taken.at, rows: taken.body } } : { status: 503, body: { error: state } };
  if (taken.state !== 'go') return kept(taken.state);
  try {
    for (let attempt = 0; attempt < 2; attempt++) {
      token ??= await signIn(store, account, get);
      const response = await get(TDX + ask.path, { headers: { Authorization: `Bearer ${token}`, 'Accept-Encoding': 'gzip' }, signal: AbortSignal.timeout(12_000) });
      if (response.status === 401 && attempt === 0) { await response.body?.cancel(); token = null; continue; }
      if (!response.ok) { await response.body?.cancel(); return kept('source'); }
      const raw = await response.text();
      if (raw.length > 6_000_000) return kept('source');
      const parsed = JSON.parse(raw), list = Array.isArray(parsed) ? parsed : parsed?.TrainLiveBoards;
      if (!Array.isArray(list)) return kept('source');
      const rows = ask.read(list.filter((row) => row && typeof row === 'object')), at = Math.floor(now());
      await store.keep(ask.key, rows, 1 + new TextEncoder().encode(raw).length / BYTES_PER_CALL);
      return { status: 200, body: { at, rows } };
    }
  } catch { /* A slow or broken source: what is kept, or nothing. */ }
  return kept('source');
}

async function signIn(store: Store, account: { id: string; secret: string }, get: typeof fetch): Promise<string> {
  const response = await get(TDX + '/auth/realms/TDXConnect/protocol/openid-connect/token', {
    method: 'POST', signal: AbortSignal.timeout(12_000), headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'client_credentials', client_id: account.id, client_secret: account.secret }),
  });
  if (!response.ok) {
    await response.body?.cancel();
    if (response.status >= 400 && response.status < 500 && response.status !== 429) await store.keepToken(REFUSED, REFUSED_FOR);
    throw new Error('sign-in');
  }
  const { access_token: token, expires_in: seconds } = await response.json();
  if (typeof token !== 'string') throw new Error('sign-in');
  await store.keepToken(token, Math.min(Number(seconds) || 3_600, 86_400) - 600);
  return token;
}
