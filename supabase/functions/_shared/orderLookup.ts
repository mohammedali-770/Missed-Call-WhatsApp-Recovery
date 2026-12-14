/**
 * "Did this number place an order after the missed call?" — provider-neutral.
 *
 * Customers order at the Lazywait online store (order.lazywait.com/store/spicymeal),
 * so orders live in Lazywait, not in this project. No order source is connected
 * yet: Lazywait has not confirmed an API or webhook that lists orders by customer
 * phone and date, including online-store orders. Until one exists, both functions
 * here answer 'unavailable' and nothing is guessed. When it does, an adapter
 * (or a small proxy) answers this contract:
 *
 *   POST <ORDER_LOOKUP_URL>
 *   Authorization: Bearer <ORDER_LOOKUP_TOKEN>
 *   { "phone_e164": "+9665XXXXXXXX", "since": "<ISO-8601>", "until": "<ISO-8601>" (optional) }
 *   -> 200 { "has_order": true | false,
 *            "orders": [ { "order_ref": "<order id>", "order_number": "…",
 *                          "created_at": "<ISO-8601>", "total": 52.5, "status": "delivered" } ] }
 *
 * `has_order` covers [since, now) and is used before sending (Phase 3).
 * `orders` lists the orders in [since, until) and is used for recovery
 * reporting (Phase 5); the receiving database re-checks the window.
 *
 * Matching the phone in whatever format the order system stores it is the
 * endpoint's job. Anything other than a clean 200 with a boolean is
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

export interface SmaOrder {
  order_ref: string;
  order_number: string | null;
  created_at: string;
  total: number | null;
  status: string | null;
}

/** Orders for a number in [since, until), or 'unavailable'. */
export function createOrderLister(cfg: OrderLookupConfig) {
  const f = cfg.fetchImpl ?? fetch;
  return async (phoneE164: string, since: Date, until: Date): Promise<SmaOrder[] | 'unavailable'> => {
    if (!cfg.url || !cfg.token) return 'unavailable';
    try {
      const resp = await f(cfg.url, {
        method: 'POST',
        headers: { 'Authorization': `Bearer ${cfg.token}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ phone_e164: phoneE164, since: since.toISOString(), until: until.toISOString() }),
        signal: AbortSignal.timeout(cfg.timeoutMs ?? 5_000),
      });
      if (!resp.ok) return 'unavailable';
      const body = await resp.json().catch(() => null);
      if (!body || !Array.isArray(body.orders)) return 'unavailable';
      const out: SmaOrder[] = [];
      for (const o of body.orders) {
        if (!o || typeof o.order_ref !== 'string' || !o.order_ref || typeof o.created_at !== 'string') return 'unavailable';
        if (Number.isNaN(Date.parse(o.created_at))) return 'unavailable';
        out.push({
          order_ref: o.order_ref,
          order_number: typeof o.order_number === 'string' ? o.order_number : null,
          created_at: o.created_at,
          total: typeof o.total === 'number' && Number.isFinite(o.total) ? o.total : null,
          status: typeof o.status === 'string' ? o.status : null,
        });
      }
      return out;
    } catch {
      return 'unavailable';
    }
  };
}
