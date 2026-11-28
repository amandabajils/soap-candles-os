// Lectura de correos de Atrápalo desde Gmail (solo lectura, gmail.readonly).
// Fase 1: diagnóstico. {"mode":"probe"} comprueba el acceso y resume remitentes y asuntos de Atrápalo.
// {"mode":"samples","n":k} devuelve el texto de k correos recientes para estudiar las plantillas.
// Autorización: clave de servidor o token de cron.

const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });

async function gmailToken(): Promise<string> {
  const id = Deno.env.get("GMAIL_CLIENT_ID"), secret = Deno.env.get("GMAIL_CLIENT_SECRET"), refresh = Deno.env.get("GMAIL_REFRESH_TOKEN");
  if (!id || !secret || !refresh) throw new Error("gmail_not_configured");
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ client_id: id, client_secret: secret, refresh_token: refresh, grant_type: "refresh_token" }),
    signal: AbortSignal.timeout(12000),
  });
  const t = await r.json();
  if (!r.ok || typeof t.access_token !== "string") throw new Error("gmail_token_" + (t.error ?? r.status));
  return t.access_token;
}

async function gmail(token: string, path: string) {
  const r = await fetch("https://gmail.googleapis.com/gmail/v1/users/me/" + path, {
    headers: { authorization: "Bearer " + token }, signal: AbortSignal.timeout(15000),
  });
  const body = await r.json();
  if (!r.ok) throw new Error("gmail_http_" + r.status + ": " + (body.error?.message ?? "").slice(0, 160));
  return body;
}

const header = (m: { payload?: { headers?: { name: string; value: string }[] } }, n: string) =>
  m.payload?.headers?.find((h) => h.name.toLowerCase() === n)?.value ?? "";

function decode(data: string) {
  const bin = atob(data.replace(/-/g, "+").replace(/_/g, "/"));
  return new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
}

// deno-lint-ignore no-explicit-any
function textOf(part: any): string {
  if (!part) return "";
  if (part.mimeType === "text/plain" && part.body?.data) return decode(part.body.data);
  if (part.parts) {
    const plain = part.parts.map(textOf).filter(Boolean);
    if (plain.length) return plain.join("\n");
  }
  if (part.mimeType === "text/html" && part.body?.data) {
    return decode(part.body.data).replace(/<style[\s\S]*?<\/style>/gi, "").replace(/<br\s*\/?>/gi, "\n")
      .replace(/<\/(p|div|tr|td|li|h\d)>/gi, "\n").replace(/<[^>]+>/g, " ").replace(/&nbsp;/g, " ")
      .replace(/&amp;/g, "&").replace(/[ \t]+/g, " ").replace(/\n\s*\n+/g, "\n").trim();
  }
  return "";
}

const QUERY = "from:atrapalo newer_than:120d";
const BOOKING_QUERY = "from:atrapalo-no-reply@atrapalo.com subject:Localizador";

// Europe/Madrid wall time -> ISO UTC
function madridToUtc(y: number, mo: number, d: number, h: number, mi: number): string {
  const guess = Date.UTC(y, mo - 1, d, h, mi);
  const parts = new Intl.DateTimeFormat("en-GB", { timeZone: "Europe/Madrid", hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit" })
    .formatToParts(new Date(guess)).reduce((a: Record<string, string>, p) => (a[p.type] = p.value, a), {});
  const asMadrid = Date.UTC(+parts.year, +parts.month - 1, +parts.day, +parts.hour, +parts.minute);
  return new Date(guess - (asMadrid - guess)).toISOString();
}
const euros = (s?: string) => s ? Number(s.replace(/[^\d,]/g, "").replace(",", ".")) : NaN;

export type Parsed = {
  message_id: string; received_at: string; kind: "confirmed" | "cancelled"; localizador: string;
  starts_at: string | null; name: string | null; seats: number | null; unit_price: number | null; total: number | null; line_status: string | null;
  problem?: string;
};

// deno-lint-ignore no-explicit-any
export function parseBooking(m: any, text: string): Parsed {
  const subject = header(m, "subject");
  const loc = subject.match(/\bA\d{7,9}\b/)?.[0] ?? text.match(/\bA\d{7,9}\b/)?.[0] ?? "";
  const kind = /Cancelaci/i.test(subject) ? "cancelled" : "confirmed";
  const base: Parsed = { message_id: m.id, received_at: new Date(Number(m.internalDate)).toISOString(), kind, localizador: loc,
    starts_at: null, name: null, seats: null, unit_price: null, total: null, line_status: null };
  const when = text.match(/el d[ií]a (\d{2})\/(\d{2})\/(\d{4}) a las (\d{1,2}):(\d{2})h/);
  if (when) base.starts_at = madridToUtc(+when[3], +when[2], +when[1], +when[4], +when[5]);
  const lines = text.split("\n").map((l) => l.replace(/Â/g, "").trim()).filter(Boolean);
  const head = lines.indexOf("Estado");
  const at = lines.indexOf(loc, head + 1);
  if (head < 0 || at < 0) return { ...base, problem: "table_not_found" };
  base.name = lines[head + 1] ?? null;
  // tras el localizador: tipo actividad, tipo asistentes, P/U, cantidad, gastos, total, estado
  base.unit_price = euros(lines[at + 3]);
  base.seats = Number(lines[at + 4]);
  base.total = euros(lines[at + 6]);
  base.line_status = lines[at + 7] ?? null;
  if (!loc) base.problem = "no_localizador";
  else if (!base.starts_at) base.problem = "no_date";
  else if (!Number.isInteger(base.seats) || (base.seats ?? 0) < 1) base.problem = "no_seats";
  return base;
}

async function rest(path: string) {
  const url = Deno.env.get("SUPABASE_URL")!, key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const r = await fetch(url + "/rest/v1/" + path, { headers: { apikey: key, authorization: "Bearer " + key } });
  if (!r.ok) throw new Error("db_" + r.status);
  return r.json();
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST required" }, 405);
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const cron = Deno.env.get("SHOPIFY_RECOVERY_CRON_TOKEN");
  const ok = (service && req.headers.get("authorization") === "Bearer " + service) ||
    (!!cron && cron.length >= 24 && req.headers.get("x-recovery-cron-token") === cron);
  if (!ok) return json({ error: "unauthorized" }, 401);

  let body: { mode?: string; n?: number; q?: string } = {};
  try { body = await req.json(); } catch { /* vacío */ }
  try {
    const token = await gmailToken();
    const profile = await gmail(token, "profile");
    if (body.mode === "samples") {
      const n = Math.min(20, Math.max(1, Number(body.n) || 5));
      const list = await gmail(token, "messages?maxResults=" + n + "&q=" + encodeURIComponent(body.q || QUERY));
      const out = [];
      for (const { id } of list.messages ?? []) {
        const m = await gmail(token, "messages/" + id + "?format=full");
        out.push({ id, date: header(m, "date"), from: header(m, "from"), subject: header(m, "subject"), text: textOf(m.payload).slice(0, 4000) });
      }
      return json({ ok: true, account: profile.emailAddress, samples: out });
    }
    if (body.mode === "events" || body.mode === "apply") {
      // Solo correos que aún no se han procesado (dedupe por ID) para no releer todo el buzón cada vez.
      const done = new Set((await rest("external_sync_events?provider=eq.atrapalo&event_type=eq.gmail_booking&select=external_id&limit=10000"))
        .map((x: { external_id: string }) => x.external_id));
      const ids: string[] = [];
      let page: string | undefined;
      do {
        const l = await gmail(token, "messages?maxResults=100&q=" + encodeURIComponent(BOOKING_QUERY) + (page ? "&pageToken=" + page : ""));
        for (const x of l.messages ?? []) if (!done.has(x.id)) ids.push(x.id);
        page = l.nextPageToken;
      } while (page && ids.length < 500);
      const events = [], unparsed = [];
      for (const id of ids) {
        const m = await gmail(token, "messages/" + id + "?format=full");
        const p = parseBooking(m, textOf(m.payload));
        if (p.problem) unparsed.push({ id, problem: p.problem });
        else events.push({ message_id: p.message_id, received_at: p.received_at, kind: p.kind, localizador: p.localizador,
          starts_at: p.starts_at, name: p.name, seats: p.seats, total: p.total });
      }
      if (body.mode === "events") return json({ ok: true, new_emails: ids.length, events, unparsed });
      let result = null;
      if (events.length) {
        const url = Deno.env.get("SUPABASE_URL")!, key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
        const r = await fetch(url + "/rest/v1/rpc/os_import_atrapalo_gmail", {
          method: "POST", headers: { apikey: key, authorization: "Bearer " + key, "content-type": "application/json" },
          body: JSON.stringify({ p_events: events }),
        });
        if (!r.ok) throw new Error("import_http_" + r.status + ": " + (await r.text()).slice(0, 200));
        result = (await r.json())[0];
      }
      if (unparsed.length) console.error("atrapalo-gmail-sync unparsed", JSON.stringify(unparsed));
      return json({ ok: true, new_emails: ids.length, unparsed, result });
    }
    if (body.mode === "cowlendar_acquisition") {
      // Correos de Cowlendar con la respuesta «¿Cómo nos has conocido?» -> captación de reservas antiguas.
      const MONTHS: Record<string, number> = { enero: 1, febrero: 2, marzo: 3, abril: 4, mayo: 5, junio: 6, julio: 7, agosto: 8, septiembre: 9, octubre: 10, noviembre: 11, diciembre: 12 };
      const ids: string[] = [];
      let page: string | undefined;
      do {
        const l = await gmail(token, "messages?maxResults=100&q=" + encodeURIComponent("from:no-reply@emails.cowlendar.com \"nos has conocido\"") + (page ? "&pageToken=" + page : ""));
        for (const x of l.messages ?? []) ids.push(x.id);
        page = l.nextPageToken;
      } while (page && ids.length < 800);
      const items = [];
      let unparsed = 0;
      for (const id of ids) {
        const m = await gmail(token, "messages/" + id + "?format=full");
        const lines = textOf(m.payload).split("\n").map((l) => l.trim()).filter(Boolean);
        const after = (label: string) => { const i = lines.findIndex((l) => l.replace(/[¿?]/g, "").toLowerCase() === label); return i >= 0 ? lines[i + 1] : null; };
        const when = lines.join(" ").match(/(\d{1,2}) de ([a-záéíóú]+) de (\d{4}), (\d{1,2}):(\d{2})/i);
        const answer = after("cómo nos has conocido");
        if (!when || !MONTHS[when[2].toLowerCase()] || !answer) { unparsed++; continue; }
        items.push({ message_id: id, email: after("correo electrónico"), name: after("nombre"), answer,
          starts_at: madridToUtc(+when[3], MONTHS[when[2].toLowerCase()], +when[1], +when[4], +when[5]) });
      }
      if ((body as { dry?: boolean }).dry) return json({ ok: true, items });
      const url = Deno.env.get("SUPABASE_URL")!, key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
      const r = await fetch(url + "/rest/v1/rpc/os_import_cowlendar_acquisition_emails", {
        method: "POST", headers: { apikey: key, authorization: "Bearer " + key, "content-type": "application/json" },
        body: JSON.stringify({ p_items: items }),
      });
      if (!r.ok) throw new Error("acq_http_" + r.status + ": " + (await r.text()).slice(0, 200));
      return json({ ok: true, emails: ids.length, parsed: items.length, unparsed, result: (await r.json())[0] });
    }
    if (body.mode === "compare") {
      // 1. Leer todos los correos de reserva (paginado) y quedarse con el más reciente por localizador.
      const ids: string[] = [];
      let page: string | undefined;
      do {
        const l = await gmail(token, "messages?maxResults=100&q=" + encodeURIComponent(BOOKING_QUERY) + (page ? "&pageToken=" + page : ""));
        for (const x of l.messages ?? []) ids.push(x.id);
        page = l.nextPageToken;
      } while (page && ids.length < 1000);
      const parsed: Parsed[] = [];
      for (const id of ids) {
        const m = await gmail(token, "messages/" + id + "?format=full");
        parsed.push(parseBooking(m, textOf(m.payload)));
      }
      const latest = new Map<string, Parsed>();
      for (const p of parsed.filter((p) => !p.problem).sort((a, b) => a.received_at.localeCompare(b.received_at))) latest.set(p.localizador, p);

      // 2. Estado del OS
      const res = await rest("reservations?source=eq.atrapalo&select=id,external_reference,seats,status,session_id");
      const ses = await rest("workshop_sessions?select=id,starts_at&starts_at=gte.2026-09-01");
      const led = await rest("atrapalo_booking_ledger?select=external_reference,booking_status,seats,original_session_at,actual_session_at");
      const sessAt = new Map(ses.map((s: { id: string; starts_at: string }) => [s.id, new Date(s.starts_at).toISOString()]));
      const sessByTime = new Map(ses.map((s: { id: string; starts_at: string }) => [new Date(s.starts_at).toISOString(), s.id]));
      // deno-lint-ignore no-explicit-any
      const osBy = new Map(res.map((r: any) => [r.external_reference, r]));
      // deno-lint-ignore no-explicit-any
      const ledBy = new Map(led.map((l: any) => [l.external_reference, l]));

      const diffs = [];
      let same = 0;
      for (const [loc, p] of latest) {
        // deno-lint-ignore no-explicit-any
        const r: any = osBy.get(loc); const l: any = ledBy.get(loc);
        const issues: string[] = [];
        const emailActive = p.kind === "confirmed";
        if (!r) { if (emailActive) issues.push("falta_en_OS"); }
        else {
          if (emailActive && r.status !== "confirmed") issues.push("OS_" + r.status + "_correo_confirmada");
          if (!emailActive && r.status === "confirmed") issues.push("OS_confirmada_correo_cancelada");
          if (emailActive && r.seats !== p.seats) issues.push("plazas_OS_" + r.seats + "_correo_" + p.seats);
          if (emailActive && sessAt.get(r.session_id) !== p.starts_at) issues.push("fecha_distinta");
        }
        if (emailActive && !sessByTime.has(p.starts_at!)) issues.push("no_hay_taller_a_esa_hora");
        const ledgerState = l ? l.booking_status : null;
        if (!l && emailActive) issues.push("falta_en_registro_ventas");
        if (l && !emailActive && ledgerState === "confirmed") issues.push("registro_ventas_confirmada_correo_cancelada");
        if (issues.length) diffs.push({ localizador: loc, correo: p.kind, fecha: p.starts_at, plazas: p.seats, total: p.total, recibido: p.received_at, os: r?.status ?? null, registro: ledgerState, issues });
        else same++;
      }
      // deno-lint-ignore no-explicit-any
      const onlyOs = res.filter((r: any) => !latest.has(r.external_reference)).map((r: any) => ({ localizador: r.external_reference, os: r.status, plazas: r.seats }));
      return json({ ok: true, emails: ids.length, unparsed: parsed.filter((p) => p.problem).map((p) => ({ id: p.message_id, problem: p.problem })),
        localizadores: latest.size, coinciden: same, diferencias: diffs, solo_en_OS: onlyOs });
    }
    // probe
    const list = await gmail(token, "messages?maxResults=200&q=" + encodeURIComponent(QUERY));
    const senders: Record<string, number> = {}, subjects: Record<string, number> = {};
    for (const { id } of (list.messages ?? []).slice(0, 200)) {
      const m = await gmail(token, "messages/" + id + "?format=metadata&metadataHeaders=From&metadataHeaders=Subject");
      const from = header(m, "from").replace(/.*</, "").replace(/>.*/, "");
      const subject = header(m, "subject").replace(/\b[A-Z]?\d{6,}\b/g, "#").replace(/\d{1,2}\/\d{1,2}\/\d{2,4}/g, "<fecha>").slice(0, 90);
      senders[from] = (senders[from] ?? 0) + 1;
      subjects[subject] = (subjects[subject] ?? 0) + 1;
    }
    return json({ ok: true, account: profile.emailAddress, messages: list.resultSizeEstimate ?? 0, senders, subjects });
  } catch (e) {
    return json({ ok: false, error: (e as Error).message }, 502);
  }
});
