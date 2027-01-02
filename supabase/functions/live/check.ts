// Asks TDX what a phone would, once for each kind of question, and prints how its answers read. Six calls; run by hand
// (TestFlight workflow, `check-live-arrivals`). Everything printed is public transit data.
import { answer, question, type Store } from './relay.ts';

const asked = ['city=txg&stop=干城站', 'city=khh&stop=高鐵左營站', 'city=tnn&stop=臺南轉運站', 'city=tyn&stop=高鐵桃園站', 'city=thb&stop=臺北轉運站', 'rail=tra'];
let token: string | null = null, units = 0;
const store: Store = {
  take: () => Promise.resolve({ state: 'go', body: null, at: 0 }), keep: (_key, _body, used) => { units = used; return Promise.resolve(); },
  token: () => Promise.resolve(token), keepToken: (value) => { token = value; return Promise.resolve(); },
};
const account = { id: (Deno.env.get('TDX_CLIENT_ID') ?? '').trim(), secret: (Deno.env.get('TDX_CLIENT_SECRET') ?? '').trim() };
const get = (async (input: string, init?: RequestInit) => {
  const response = await fetch(input, init);
  if (!input.includes('/openid-connect/')) {
    const raw = await response.clone().text();
    console.log(`HTTP ${response.status}, ${raw.length} characters, first: ${raw.slice(0, 700)}`);
  }
  return response;
}) as typeof fetch;
let failed = 0;
for (const [index, text] of asked.entries()) {
  if (index) await new Promise((done) => setTimeout(done, 13_000));
  console.log('\n== ' + text);
  const { status, body } = await answer(question(new URL('https://x/live?' + text))!, store, account, get);
  const rows = (body.rows ?? []) as unknown[];
  console.log(status, rows.length, 'rows', units.toFixed(2), 'units', JSON.stringify(rows.slice(0, 12)));
  if (status !== 200) failed++;
}
if (failed) Deno.exit(1);
