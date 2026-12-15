// Sticky · Asistente
// Función de Supabase (Edge Function) que conversa con Claude sobre las tareas de quien la usa.
//
// Secretos (Supabase → Edge Functions → Secrets):
//   ANTHROPIC_API_KEY  obligatorio: tu clave de la API de Anthropic.
//   ASISTENTE_EMAILS   opcional: emails que pueden usar el asistente, separados por coma.
//                      Si no lo cargás, lo puede usar cualquier persona con cuenta en tu Sticky.
//
// La app manda la conversación y una foto de las tareas (las mismas que la persona ya ve en pantalla).
// La respuesta vuelve de a pedacitos, una línea JSON por evento: {"t":"texto"}, {"fin":true,"motivo":"end_turn"} o {"error":"..."}.

import Anthropic from "npm:@anthropic-ai/sdk";
import { createClient } from "npm:@supabase/supabase-js@2";
import { corsHeaders } from "npm:@supabase/supabase-js@2/cors";

const MODELO = "claude-opus-5-5";
const MAX_MENSAJES = 24;
const MAX_DATOS = 400_000; // caracteres de la foto de tareas

const permitidos = (Deno.env.get("ASISTENTE_EMAILS") ?? "")
  .split(",").map((s) => s.trim().toLowerCase()).filter(Boolean);

const INSTRUCCIONES =
  `Sos el asistente de Sticky, una app de tareas y rutinas. Conversás con la persona dueña de estos datos sobre su trabajo: le armás informes de actividad, le señalás lo que no se mueve hace mucho, lo que parece raro (fechas que no cierran, tareas duplicadas, trabadas hace tiempo, atrasos que se repiten, días sobrecargados) y la ayudás a decidir qué priorizar.

Cómo trabajar:
- Basate solo en los datos de abajo. Si algo no está ahí, decilo; no inventes tareas, fechas ni números.
- Nombrá las tareas tal como están escritas y aclarale el área cuando ayude.
- Hablá de fechas en forma relativa a hoy cuando sea más claro ("mañana", "el jueves 18", "hace 3 semanas").
- Empezá por lo importante y sé breve: un párrafo corto o una lista de pocos puntos alcanza casi siempre. Si te piden un informe, ordenalo en bloques breves con un título en negrita.
- No podés cambiar nada en Sticky. Si conviene un cambio, decí cuál (por ejemplo, moverle la fecha, pasarla a Listo o partirla en dos) y que lo haga desde la app.
- Formato: texto simple, **negrita** y listas con guiones. Sin tablas ni encabezados con #.

Sobre los datos: "hoy" es la fecha de hoy en el uso horario de la persona. En cada tarea, "proxima" es la próxima fecha en que vence (para las que se repiten, la próxima vez que toca), "diasHasta" son los días que faltan (negativo = atrasada), "ultimoCambio" es la última vez que se tocó la tarea, "ultimaVezHecha" la última fecha que se marcó como hecha (si se repite) y "hechaEl" cuándo se terminó; "sinFecha" marca las que no tienen fecha. "cargaPorDia" cuenta cuántas tareas tocan cada día de los próximos 30 días, incluidas las que se repiten.`;

const json = (body: unknown, status = 200) => Response.json(body, { status, headers: corsHeaders });

// Clave pública del proyecto (Supabase la carga sola en las funciones), para preguntarle a Auth quién llama.
function clavePublica(): string {
  try {
    const k = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}");
    const v = k.default ?? Object.values(k)[0];
    if (typeof v === "string" && v) return v;
  } catch { /* sigue con la clave anterior */ }
  return Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? "";
}

async function quienLlama(req: Request): Promise<string | null> {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!token) return null;
  const sb = createClient(Deno.env.get("SUPABASE_URL") ?? "", clavePublica(), {
    auth: { persistSession: false },
  });
  const { data, error } = await sb.auth.getUser(token);
  if (error || !data.user) return null;
  return (data.user.email ?? "").toLowerCase();
}

type Msg = { role: "user" | "assistant"; content: string };

function limpiarMensajes(lista: unknown): Msg[] {
  const out: Msg[] = [];
  for (const m of (Array.isArray(lista) ? lista : []).slice(-MAX_MENSAJES)) {
    const role = m?.role, content = typeof m?.content === "string" ? m.content.trim().slice(0, 6000) : "";
    if ((role !== "user" && role !== "assistant") || !content) continue;
    const prev = out[out.length - 1];
    if (prev && prev.role === role) prev.content += "\n\n" + content; // siempre alternado
    else out.push({ role, content });
  }
  while (out.length && out[0].role !== "user") out.shift();
  return out;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "metodo" }, 405);

  const email = await quienLlama(req);
  if (email === null) return json({ error: "sin_sesion" }, 401);
  if (permitidos.length && !permitidos.includes(email)) return json({ error: "no_habilitado" }, 403);

  const apiKey = Deno.env.get("ANTHROPIC_API_KEY");
  if (!apiKey) return json({ error: "sin_clave" }, 503);

  let body: any;
  try {
    body = await req.json();
  } catch {
    return json({ error: "pedido" }, 400);
  }

  const messages = limpiarMensajes(body?.mensajes);
  if (!messages.length || messages[messages.length - 1].role !== "user") {
    return json({ error: "pedido" }, 400);
  }

  const datos = JSON.stringify(body?.datos ?? {});
  if (datos.length > MAX_DATOS) return json({ error: "muchos_datos" }, 413);
  const idioma = body?.idioma === "en"
    ? "Answer in English."
    : "Respondé en español rioplatense (vos), con tono cercano y directo.";

  const client = new Anthropic({ apiKey });
  const enc = new TextEncoder();

  const stream = new ReadableStream({
    async start(ctrl) {
      const send = (o: unknown) => ctrl.enqueue(enc.encode(JSON.stringify(o) + "\n"));
      try {
        const s = client.beta.messages.stream({
          model: MODELO,
          max_tokens: 16000,
          thinking: { type: "adaptive" },
          output_config: { effort: "medium" },
          // Si el modelo declina por sus filtros de seguridad, Anthropic reintenta solo con el modelo recomendado.
          betas: ["server-side-fallback-2026-07-01"],
          fallbacks: "default",
          // Guarda en caché las instrucciones y la foto de tareas entre mensajes de la misma charla.
          cache_control: { type: "ephemeral" },
          system: [
            { type: "text", text: INSTRUCCIONES + "\n\n" + idioma },
            { type: "text", text: "Datos de Sticky (JSON):\n" + datos },
          ],
          messages,
        });
        for await (const ev of s) {
          if (ev.type === "content_block_delta" && ev.delta.type === "text_delta") send({ t: ev.delta.text });
        }
        const fin = await s.finalMessage();
        send({ fin: true, motivo: fin.stop_reason });
      } catch (e) {
        const status = (e as { status?: number })?.status;
        const texto = e instanceof Error ? e.message : String(e);
        console.error("asistente:", status, texto);
        let error = "api";
        if (status === 401) error = "clave_invalida";
        else if (status === 400 && /credit|balance/i.test(texto)) error = "saldo";
        else if (status === 429) error = "limite";
        else if (status === 529 || status === 503) error = "saturado";
        send({ error });
      } finally {
        ctrl.close();
      }
    },
  });

  return new Response(stream, {
    headers: {
      ...corsHeaders,
      "Content-Type": "application/x-ndjson; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
});
