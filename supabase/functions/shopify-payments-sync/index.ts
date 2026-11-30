// Descarga de Shopify Payments (pagos al banco, movimientos y comisiones) a tablas propias del OS.
// Único escritor de os_shopify_payments_payouts y os_shopify_payments_transactions.
// Body opcional: {"probe": true} solo cuenta lo que hay sin escribir; {"since": "2026-10-01"}.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.80.0";

const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });

async function shopifyToken(shop: string): Promise<string> {
  const id = Deno.env.get("SHOPIFY_CLIENT_ID"), secret = Deno.env.get("SHOPIFY_CLIENT_SECRET");
  if (!id || !secret) throw new Error("client_credentials_missing");
  const r = await fetch("https://" + shop + "/admin/oauth/access_token", {
    method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "client_credentials", client_id: id, client_secret: secret }),
    signal: AbortSignal.timeout(12000),
  });
  if (!r.ok) throw new Error("token_http_" + r.status);
  const d = await r.json();
  if (!String(d.scope ?? "").split(",").includes("read_shopify_payments_payouts")) throw new Error("payouts_scope_missing");
  return d.access_token;
}

const num = (m: { amount?: string } | null | undefined) => (m?.amount == null ? null : Number(m.amount));

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST required" }, 405);
  const supa = Deno.env.get("SUPABASE_URL"), service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const shop = (Deno.env.get("SHOPIFY_SHOP_DOMAIN") ?? "").replace(/^https?:\/\//, "").replace(/\/$/, "").toLowerCase();
  const cron = Deno.env.get("SHOPIFY_RECOVERY_CRON_TOKEN");
  const authorized = req.headers.get("authorization") === "Bearer " + service ||
    (!!cron && cron.length >= 24 && req.headers.get("x-recovery-cron-token") === cron);
  if (!authorized) return json({ error: "Unauthorized" }, 401);
  if (!supa || !service || !/^[a-z0-9-]+\.myshopify\.com$/.test(shop)) return json({ error: "environment" }, 503);
  let body: { probe?: boolean; since?: string } = {};
  try { body = await req.json(); } catch { /* sin cuerpo */ }
  const since = /^\d{4}-\d{2}-\d{2}$/.test(body.since ?? "") ? body.since! : "2026-10-01";
  try {
    const token = await shopifyToken(shop);
    const gql = async (query: string, variables: Record<string, unknown> = {}) => {
      const r = await fetch("https://" + shop + "/admin/api/2026-10/graphql.json", {
        method: "POST", headers: { "content-type": "application/json", "x-shopify-access-token": token },
        body: JSON.stringify({ query, variables }), signal: AbortSignal.timeout(20000),
      });
      const d = await r.json();
      if (d.errors) throw new Error("graphql: " + JSON.stringify(d.errors).slice(0, 400));
      return d.data;
    };
    // Pagos al banco
    const payouts: Record<string, unknown>[] = [];
    let after: string | null = null;
    for (let p = 0; p < 10; p++) {
      const d = await gql(`query($after:String){ shopifyPaymentsAccount { balance { amount }
        payouts(first: 50, after: $after, reverse: true) { pageInfo { hasNextPage endCursor }
          nodes { id issuedAt status net { amount }
            summary { chargesGross { amount } chargesFee { amount } refundsFeeGross { amount } refundsFee { amount } adjustmentsGross { amount } adjustmentsFee { amount } } } } } }`, { after });
      const acc = d.shopifyPaymentsAccount;
      if (!acc) throw new Error("no_shopify_payments_account");
      if (p === 0) payouts.push({ __balance: num(acc.balance?.[0] ?? acc.balance) });
      let older = false;
      for (const n of acc.payouts.nodes) {
        if (String(n.issuedAt).slice(0, 10) < since) { older = true; continue; }
        const s = n.summary ?? {};
        payouts.push({ id: n.id, issued_at: n.issuedAt, status: n.status, net: num(n.net),
          charges_gross: num(s.chargesGross), charges_fee: num(s.chargesFee), refunds_gross: num(s.refundsFeeGross),
          refunds_fee: num(s.refundsFee), adjustments_gross: num(s.adjustmentsGross), adjustments_fee: num(s.adjustmentsFee), synced_at: new Date().toISOString() });
      }
      if (older || !acc.payouts.pageInfo.hasNextPage) break;
      after = acc.payouts.pageInfo.endCursor;
    }
    // Movimientos (cobros, reembolsos, ajustes) con su comisión
    const txs: Record<string, unknown>[] = [];
    after = null;
    for (let p = 0; p < 20; p++) {
      const d = await gql(`query($after:String,$q:String){ shopifyPaymentsAccount {
        balanceTransactions(first: 100, after: $after, query: $q) { pageInfo { hasNextPage endCursor }
          nodes { id transactionDate type test amount { amount } fee { amount } net { amount }
            associatedPayout { id status } associatedOrder { id name } } } } }`, { after, q: "processed_at:>=" + since });
      const bt = d.shopifyPaymentsAccount.balanceTransactions;
      for (const n of bt.nodes) {
        if (n.test) continue;
        txs.push({ id: n.id, transaction_date: n.transactionDate, type: n.type, amount: num(n.amount), fee: num(n.fee), net: num(n.net),
          payout_id: n.associatedPayout?.id ?? null, payout_status: n.associatedPayout?.status ?? null,
          order_gid: n.associatedOrder?.id ?? null, order_name: n.associatedOrder?.name ?? null, synced_at: new Date().toISOString() });
      }
      if (!bt.pageInfo.hasNextPage) break;
      after = bt.pageInfo.endCursor;
    }
    const balance = (payouts.shift() as { __balance: number | null }).__balance;
    if (body.probe) return json({ probe: true, balance, payouts: payouts.length, transactions: txs.length, first_payout: payouts[0] ?? null, first_tx: txs[0] ?? null });
    const db = createClient(supa, service, { auth: { persistSession: false } });
    if (payouts.length) { const r = await db.from("os_shopify_payments_payouts").upsert(payouts, { onConflict: "id" }); if (r.error) throw new Error("payouts: " + r.error.message); }
    for (let i = 0; i < txs.length; i += 500) { const r = await db.from("os_shopify_payments_transactions").upsert(txs.slice(i, i + 500), { onConflict: "id" }); if (r.error) throw new Error("txs: " + r.error.message); }
    await db.from("os_shopify_payments_balance").upsert({ id: 1, amount: balance, synced_at: new Date().toISOString() }, { onConflict: "id" });
    return json({ ok: true, balance, payouts: payouts.length, transactions: txs.length });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 502);
  }
});
