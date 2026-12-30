// GET /live?city=txg&stop=… or ?rail=tra: live arrivals outside Taipei and the railway's delays. See relay.ts.
import { createClient } from '@supabase/supabase-js';
import { answer, question, type Store } from './relay.ts';

/// What a month may cost, in calls. The free account's three points are 4,500; the timetables' own collection needs the rest.
const MONTHLY = Math.max(0, Number(Deno.env.get('LIVE_MONTHLY_CALLS') ?? '3000') || 0);

Deno.serve(async (request) => {
  const ask = request.method === 'GET' ? question(new URL(request.url)) : null;
  if (!ask) return Response.json({ error: 'invalid' }, { status: 400 });
  const url = Deno.env.get('SUPABASE_URL'), service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const id = Deno.env.get('TDX_CLIENT_ID'), secret = Deno.env.get('TDX_CLIENT_SECRET');
  if (!url || !service || !id || !secret || MONTHLY === 0) return Response.json({ error: 'not_configured' }, { status: 503 });
  const admin = createClient(url, service, { auth: { persistSession: false } });
  const store: Store = {
    async take(key, ttl) {
      const { data, error } = await admin.rpc('take_live_call', { p_key: key, p_ttl: ttl, p_month: MONTHLY, p_minute: 4 });
      if (error || !data) return { state: 'spent', body: null, at: 0 };
      return data;
    },
    async keep(key, body, units) { await admin.rpc('keep_live_answer', { p_key: key, p_body: body, p_units: units }); },
    async token() { return (await admin.rpc('live_token')).data ?? null; },
    async keepToken(token, seconds) { await admin.rpc('keep_live_token', { p_token: token, p_seconds: Math.max(0, Math.round(seconds)) }); },
  };
  const { status, body } = await answer(ask, store, { id: id.trim(), secret: secret.trim() });
  return Response.json(body, { status, headers: { 'Cache-Control': 'no-store' } });
});
