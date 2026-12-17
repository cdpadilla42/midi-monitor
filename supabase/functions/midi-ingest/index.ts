import { createHash, timingSafeEqual } from "node:crypto";
import { Buffer } from "node:buffer";

const maxBytes = 4 * 1024 * 1024;
const hexDigest = /^[0-9a-f]{64}$/;

async function ingest(request: Request): Promise<Response> {
  if (request.method !== "POST") {
    return new Response(null, { status: 405, headers: { Allow: "POST" } });
  }

  const expected = Deno.env.get("MIDI_UPLOAD_TOKEN_SHA256") ?? "";
  const owner = Deno.env.get("MIDI_OWNER_ID");
  const source = Deno.env.get("MIDI_SOURCE_ID");
  if (!hexDigest.test(expected) || !owner || !source) {
    return new Response(null, { status: 503 });
  }
  const token = request.headers.get("Authorization")?.match(
    /^Bearer ([0-9a-f]{64})$/,
  )?.[1];
  if (
    !token ||
    !timingSafeEqual(
      createHash("sha256").update(token).digest(),
      Buffer.from(expected, "hex"),
    )
  ) {
    return new Response(null, { status: 401 });
  }

  const body = request.body?.getReader();
  if (!body) return new Response(null, { status: 400 });

  let bytes = 0;
  let json = "";
  const decoder = new TextDecoder();
  for (;;) {
    const { done, value } = await body.read();
    if (done) break;
    bytes += value.byteLength;
    if (bytes > maxBytes) {
      await body.cancel();
      return new Response(null, { status: 413 });
    }
    json += decoder.decode(value, { stream: true });
  }

  try {
    const batch = JSON.parse(json + decoder.decode());
    if (
      !batch?.session || !Array.isArray(batch.events) ||
      !Array.isArray(batch.connections) || batch.events.length < 1 ||
      batch.events.length > 500 || batch.connections.length < 1 ||
      batch.connections.length > batch.events.length
    ) {
      return new Response(null, { status: 400 });
    }

    const url = Deno.env.get("SUPABASE_URL");
    const secretKeys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    const key = secretKeys.default ?? Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !key) return new Response(null, { status: 503 });

    const result = await fetch(`${url}/rest/v1/rpc/ingest_midi_batch`, {
      method: "POST",
      headers: { apikey: key, "Content-Type": "application/json" },
      body: JSON.stringify({
        p_owner: owner,
        p_source: source,
        p_session: batch.session,
        p_connections: batch.connections,
        p_events: batch.events,
      }),
    });
    if (!result.ok) {
      console.error("MIDI batch write failed", result.status);
      return new Response(null, { status: 502 });
    }
    return Response.json({ received: await result.json() });
  } catch (error) {
    if (error instanceof SyntaxError) {
      return new Response(null, { status: 400 });
    }
    console.error(
      "MIDI ingest error",
      error instanceof Error ? error.name : "",
    );
    return new Response(null, { status: 502 });
  }
}

Deno.serve(ingest);
