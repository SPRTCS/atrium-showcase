import { httpRouter } from "convex/server";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { MONTHLY_REQUEST_LIMIT } from "./proxy";

/**
 * KI-Proxy für Atrium Pro (Abo): Die App schickt System-/User-Prompt plus
 * ihre RevenueCat-App-User-ID. Der Proxy prüft das Entitlement "Atrium Pro"
 * serverseitig (RevenueCat REST, 1h-Cache), wendet ein Fair-Use-Limit an und
 * reicht die Anfrage an die Anthropic-API weiter. Der Anthropic-Key existiert
 * nur hier als Convex-Umgebungsvariable — nie in der App.
 */
const ENTITLEMENT_LOOKUP_KEY = "Atrium Pro";
const ENTITLEMENT_CACHE_MS = 60 * 60 * 1000;
const DEFAULT_MODEL = "claude-sonnet-4-6";
const MAX_TOKENS = 4096;

function jsonResponse(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

async function isProViaRevenueCat(appUserId: string): Promise<boolean> {
  const secret = process.env.REVENUECAT_SECRET_KEY;
  const project = process.env.REVENUECAT_PROJECT_ID;
  if (!secret || !project) throw new Error("RevenueCat-Konfiguration fehlt");

  const url = `https://api.revenuecat.com/v2/projects/${project}/customers/${encodeURIComponent(
    appUserId,
  )}/active_entitlements`;
  const response = await fetch(url, { headers: { Authorization: `Bearer ${secret}` } });
  if (response.status === 404) return false; // Kunde unbekannt → kein Kauf
  if (!response.ok) throw new Error(`RevenueCat ${response.status}`);
  const data = (await response.json()) as {
    items?: { entitlement?: { lookup_key?: string } }[];
  };
  return (data.items ?? []).some((i) => i.entitlement?.lookup_key === ENTITLEMENT_LOOKUP_KEY);
}

const http = httpRouter();

http.route({
  path: "/ai",
  method: "POST",
  handler: httpAction(async (ctx, request) => {
    let body: { appUserId?: string; system?: string; user?: string; model?: string };
    try {
      body = await request.json();
    } catch {
      return jsonResponse(400, { error: "Ungültiger JSON-Body" });
    }
    const { appUserId, system, user } = body;
    if (!appUserId || !user) {
      return jsonResponse(400, { error: "appUserId und user sind Pflichtfelder" });
    }

    // 1) Entitlement (mit 1h-Cache in der DB)
    const cached = await ctx.runQuery(internal.proxy.getEntitlement, { appUserId });
    let isPro: boolean;
    if (cached && Date.now() - cached.checkedAt < ENTITLEMENT_CACHE_MS) {
      isPro = cached.isPro;
    } else {
      try {
        isPro = await isProViaRevenueCat(appUserId);
      } catch (e) {
        // RevenueCat nicht erreichbar: letzten bekannten Stand nutzen, sonst ablehnen
        isPro = cached?.isPro ?? false;
      }
      await ctx.runMutation(internal.proxy.cacheEntitlement, { appUserId, isPro });
    }
    if (!isPro) {
      return jsonResponse(403, { error: "Atrium Pro erforderlich — bitte in der App freischalten." });
    }

    // 2) Fair-Use-Limit pro Monat
    const month = new Date().toISOString().slice(0, 7);
    const usage = await ctx.runQuery(internal.proxy.getUsage, { appUserId, month });
    if ((usage?.requests ?? 0) >= MONTHLY_REQUEST_LIMIT) {
      return jsonResponse(429, {
        error: "Monatliches Nutzungslimit erreicht — es wird am Monatsanfang zurückgesetzt.",
      });
    }

    // 3) An Anthropic weiterreichen
    const anthropicKey = process.env.ANTHROPIC_API_KEY;
    if (!anthropicKey) {
      return jsonResponse(503, { error: "KI-Backend noch nicht konfiguriert (ANTHROPIC_API_KEY fehlt)." });
    }
    const model =
      body.model && body.model.startsWith("claude-") ? body.model : DEFAULT_MODEL;
    const anthropicResponse = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: {
        "x-api-key": anthropicKey,
        "anthropic-version": "2023-06-01",
        "content-type": "application/json",
      },
      body: JSON.stringify({
        model,
        max_tokens: MAX_TOKENS,
        system: system ?? "",
        messages: [{ role: "user", content: user }],
      }),
    });
    if (!anthropicResponse.ok) {
      const detail = await anthropicResponse.text();
      return jsonResponse(502, { error: `Anthropic ${anthropicResponse.status}: ${detail.slice(0, 300)}` });
    }
    const result = (await anthropicResponse.json()) as {
      content?: { type: string; text?: string }[];
      usage?: { input_tokens?: number; output_tokens?: number };
    };
    const text = result.content?.find((c) => c.type === "text")?.text;
    if (!text) {
      return jsonResponse(502, { error: "Unerwartetes Anthropic-Antwortformat" });
    }

    // 4) Verbrauch buchen
    await ctx.runMutation(internal.proxy.recordUsage, {
      appUserId,
      month,
      inputTokens: result.usage?.input_tokens ?? 0,
      outputTokens: result.usage?.output_tokens ?? 0,
    });

    return jsonResponse(200, { text });
  }),
});

export default http;
