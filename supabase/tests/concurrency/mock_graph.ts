// Local stand-in for graph.facebook.com /{version}/{phone_id}/messages.
// Records every request it receives and answers like Meta, with a delay to
// widen any race window. Used ONLY by run_concurrency.sh; never real Meta.
const port = Number(Deno.env.get('MOCK_PORT') ?? '8099');
const delayMs = Number(Deno.env.get('MOCK_DELAY_MS') ?? '150');
const received: { to: string; wamid: string }[] = [];
let n = 0;
Deno.serve({ port, hostname: '127.0.0.1' }, async (req) => {
  const url = new URL(req.url);
  if (req.method === 'GET' && url.pathname === '/_received') return Response.json(received);
  const body = await req.json();
  await new Promise((r) => setTimeout(r, delayMs));
  const wamid = `wamid.MOCK${++n}`;
  received.push({ to: body.to, wamid });
  return Response.json({ messaging_product: 'whatsapp', contacts: [{ wa_id: body.to }], messages: [{ id: wamid }] });
});
