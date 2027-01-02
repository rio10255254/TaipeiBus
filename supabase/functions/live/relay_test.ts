import { assert, assertEquals } from 'jsr:@std/assert@1';
import { answer, arrivals, question, type Store, trains } from './relay.ts';

const at = 1_800_000_000;
function memory(state: 'fresh' | 'busy' | 'spent' | 'go', body: unknown[] | null = null, age = 0) {
  const kept: { key: string; body: unknown[]; units: number }[] = [], tokens: string[] = [];
  let token: string | null = null;
  const store: Store = {
    take: () => Promise.resolve({ state, body, at: at - age }),
    keep: (key, body, units) => { kept.push({ key, body, units }); return Promise.resolve(); },
    token: () => Promise.resolve(token), keepToken: (value) => { token = value; tokens.push(value); return Promise.resolve(); },
  };
  return { store, kept, tokens, set: (value: string) => { token = value; } };
}
function source(reply: (path: string, call: number) => Response) {
  const calls: { url: string; headers: Headers }[] = [];
  const get = ((input: string, init?: RequestInit) => {
    calls.push({ url: String(input), headers: new Headers(init?.headers) });
    return Promise.resolve(String(input).includes('/token') ? Response.json({ access_token: `t${calls.length}`, expires_in: 86_400 }) : reply(String(input), calls.length));
  }) as typeof fetch;
  return { get, calls };
}
const account = { id: 'id', secret: 'secret' }, stop = question(new URL('https://x/live?city=txg&stop=臺中車站'))!;

Deno.test('only known cities and plausible stop names are asked for', () => {
  assertEquals(stop.key, 'bus:txg:臺中車站');
  assert(stop.path.startsWith('/api/basic/v2/Bus/EstimatedTimeOfArrival/City/Taichung?'));
  assert(question(new URL("https://x/live?city=thb&stop=O'x"))!.path.includes(encodeURIComponent("'O''x'")));
  for (const bad of ['?city=tpe&stop=a', '?city=txg', '?city=toString&stop=a', `?city=txg&stop=${'站'.repeat(41)}`, '?city=txg&stop=a%0Ab', '?rail=thsr', '']) {
    assertEquals(question(new URL('https://x/live' + bad)), null, bad);
  }
});
Deno.test('arrivals become seconds or a status', () => {
  const row = { RouteUID: 'TXG1', SubRouteUID: 'TXG1', Direction: 0, StopSequence: 7, StopStatus: 0, EstimateTime: 125, SrcUpdateTime: '2026-12-30T12:00:00+08:00' };
  assertEquals(arrivals([row, { ...row, EstimateTime: undefined, StopStatus: 3 }, { ...row, StopStatus: 1, EstimateTime: 900 }, { ...row, StopStatus: 0, EstimateTime: null }, { ...row, Direction: 2 }]).map((r) => (r as number[])[4]), [125, -3, 900]);
  assertEquals((arrivals([row])[0] as number[])[5], 1_798_603_200);
  // Not on the road yet, but the sign says when it comes; a time gone by says nothing.
  const waiting = { ...row, StopStatus: 1, EstimateTime: undefined };
  assertEquals(['2026-12-30T12:28:00+08:00', '2026-12-30T11:58:00+08:00', undefined].map((NextBusTime) => (arrivals([{ ...waiting, NextBusTime }])[0] as number[])[4]), [1_680, -1, -1]);
  assertEquals(trains([{ TrainNo: '123', StationID: '1000', TrainStationStatus: 2, DelayTime: 7, UpdateTime: 'x' }, { TrainNo: 'abc', DelayTime: 1 }, { TrainNo: '1', DelayTime: -3 }]), [['123', '1000', 2, 7, 0]]);
});
Deno.test('a kept answer costs nothing', async () => {
  const { get, calls } = source(() => Response.json([]));
  for (const state of ['fresh', 'busy', 'spent'] as const) {
    const result = await answer(stop, memory(state, [['TXG1']], 60).store, account, get, () => at);
    assertEquals([result.status, result.body.at], [200, at - 60]);
  }
  assertEquals((await answer(stop, memory('spent', [['TXG1']], 600).store, account, get, () => at)).status, 503, 'Ten minutes old is no answer');
  assertEquals((await answer(stop, memory('spent').store, account, get, () => at)).body.error, 'spent');
  assertEquals(calls.length, 0);
});
Deno.test('it signs in once, asks once and counts the size', async () => {
  const { get, calls } = source(() => Response.json([{ RouteUID: 'TXG1', Direction: 1, EstimateTime: 60, StopStatus: 0, Note: 'x'.repeat(200_000) }]));
  const { store, kept, tokens } = memory('go');
  const first = await answer(stop, store, account, get, () => at);
  assertEquals(first.body, { at, rows: [['TXG1', 'TXG1', 1, 0, 60, 0]] });
  await answer(stop, store, account, get, () => at);
  assertEquals([calls.length, tokens.length], [3, 1]);
  assert(kept[0].units > 2.9 && kept[0].units < 3.1, String(kept[0].units));
});
Deno.test('an expired token is renewed, a failing source leaves what is kept', async () => {
  const old = memory('go'); old.set('old');
  const renewed = source((_, call) => call === 1 ? new Response('', { status: 401 }) : Response.json({ TrainLiveBoards: [{ TrainNo: '1', DelayTime: 0 }] }));
  assertEquals((await answer(question(new URL('https://x/live?rail=tra'))!, old.store, account, renewed.get, () => at)).status, 200);
  assertEquals(renewed.calls.map((c) => c.headers.get('Authorization')), ['Bearer old', null, 'Bearer t2']);
  const busy = source(() => new Response('', { status: 429 }));
  assertEquals((await answer(stop, memory('go', [['TXG1']], 70).store, account, busy.get, () => at)).status, 200);
  assertEquals((await answer(stop, memory('go').store, account, busy.get, () => at)).body.error, 'source');
  const broken = (() => Promise.reject(new Error('x'))) as typeof fetch;
  assertEquals((await answer(stop, memory('go').store, account, broken, () => at)).status, 503);
});
Deno.test('a refused account is left alone, and phones are told to wait', async () => {
  const refused = (() => { let calls = 0; return { get: (() => { calls++; return Promise.resolve(Response.json({ error: 'unauthorized_client' }, { status: 400 })); }) as typeof fetch, count: () => calls }; })();
  const { store, tokens } = memory('go'); let taken = 0; const take = store.take;
  store.take = (key, ttl) => { taken++; return take(key, ttl); };
  assertEquals((await answer(stop, store, account, refused.get, () => at)).body.error, 'source');
  assertEquals((await answer(stop, store, account, refused.get, () => at)).body.error, 'spent');
  assertEquals([refused.count(), taken, tokens.length], [1, 1, 1], 'The second asks nobody and counts nothing');
  // A moment's trouble of theirs is no refusal.
  for (const status of [429, 500, 503]) {
    const trouble = memory('go');
    await answer(stop, trouble.store, account, (() => Promise.resolve(new Response('', { status }))) as typeof fetch, () => at);
    assertEquals(trouble.tokens.length, 0, String(status));
  }
});
