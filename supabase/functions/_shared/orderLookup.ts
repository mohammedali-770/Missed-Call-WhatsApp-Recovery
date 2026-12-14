/**
 * "Did this number place an SMA order after the missed call?"
 *
 * SMA's orders live in a DIFFERENT Supabase project, so this is an HTTP call to
 * a lookup endpoint that SMA has to expose (not built yet: it is an SMA change and
 * goes through SMA's own PR and approval rules). Contract this side expects:
 *
 *   POST <SMA_ORDER_LOOKUP_URL>
 *   Authorization: Bearer <SMA_ORDER_LOOKUP_TOKEN>
 *   { "phone_e164": "+9665XXXXXXXX", "since": "<ISO-8601 instant>" }
 *   -> 200 { "has_order": true | false }
 *
 * SMA stores orders.customer_phone as 9665XXXXXXXX (no '+'); matching that is
 * the endpoint's job. Anything other than a clean 200 with a boolean is
 * 'unavailable'; what that means for a send is decided by
 * settings.order_check_required (see process-missed-calls).
 */

export type OrderCheck = 'no_order' | 'ordered' | 'unavailable';

export interface OrderLookupConfig {
  url: string | undefined;
  token: string | undefined;
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
}

export function createOrderLookup(cfg: OrderLookupConfig) {
  const f = cfg.fetchImpl ?? fetch;
  return async (phoneE164: string, since: Date): Promise<OrderCheck> => {
    if (!cfg.url || !cfg.token) return 'unavailable';
    try {
      const resp = await f(cfg.url, {
        method: 'POST',
        headers: { 'Authorization': `Bearer ${cfg.token}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ phone_e164: phoneE164, since: since.toISOString() }),
        signal: AbortSignal.timeout(cfg.timeoutMs ?? 5_000),
      });
      if (!resp.ok) return 'unavailable';
      const body = await resp.json().catch(() => null);
      if (body && typeof body.has_order === 'boolean') return body.has_order ? 'ordered' : 'no_order';
      return 'unavailable';
    } catch {
      return 'unavailable';
    }
  };
}
