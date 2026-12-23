import { NextRequest, NextResponse } from "next/server";


const SAFE_ID = /^[a-zA-Z0-9_-]{3,80}$/;

function isAllowed(method: string, segments: string[]): boolean {
  if (method === "GET") {
    if (segments.length === 1 && (segments[0] === "health" || segments[0] === "runs")) {
      return true;
    }
    if (segments.length === 2 && segments[0] === "mesh" && segments[1] === "status") {
      return true;
    }
    if (segments.length === 2 && segments[0] === "runs") {
      return segments[1] === "active" || SAFE_ID.test(segments[1]);
    }
    if (
      segments.length === 3 &&
      segments[0] === "runs" &&
      SAFE_ID.test(segments[1]) &&
      segments[2] === "stream"
    ) {
      return true;
    }
    return false;
  }

  if (method === "POST") {
    if (segments.length === 1 && segments[0] === "runs") {
      return true;
    }
    if (
      segments.length === 3 &&
      segments[0] === "runs" &&
      SAFE_ID.test(segments[1]) &&
      segments[2] === "stop"
    ) {
      return true;
    }
    return false;
  }

  return false;
}

function getBaseUrl(): string {
  return (process.env.ORCHESTRATOR_URL || "http://10.100.1.10:8080").replace(/\/+$/, "");
}

async function proxy(
  request: NextRequest,
  context: { params: Promise<{ path: string[] }> },
): Promise<Response> {
  const { path: segments } = await context.params;
  if (!Array.isArray(segments) || !isAllowed(request.method, segments)) {
    return NextResponse.json(
      { error: "Orchestrator route not allowed" },
      { status: 404 },
    );
  }

  const upstreamUrl = `${getBaseUrl()}/api/${segments.map(encodeURIComponent).join("/")}`;
  const headers = new Headers();

  const accept = request.headers.get("accept");
  if (accept) headers.set("accept", accept);

  const lastEventId = request.headers.get("last-event-id");
  if (lastEventId) headers.set("last-event-id", lastEventId);

  let body: string | undefined;
  if (request.method === "POST") {
    body = await request.text();
    headers.set("content-type", request.headers.get("content-type") || "application/json");
  }

  try {
    const upstream = await fetch(upstreamUrl, {
      method: request.method,
      headers,
      body,
      cache: "no-store",
      signal: request.signal,
    });

    const contentType = upstream.headers.get("content-type") || "application/json";

    if (contentType.includes("text/event-stream")) {
      return new Response(upstream.body, {
        status: upstream.status,
        headers: {
          "Content-Type": "text/event-stream; charset=utf-8",
          "Cache-Control": "no-cache, no-transform",
          Connection: "keep-alive",
          "X-Accel-Buffering": "no",
        },
      });
    }

    const payload = await upstream.text();
    return new Response(payload, {
      status: upstream.status,
      headers: {
        "Content-Type": contentType,
        "Cache-Control": "no-store",
      },
    });
  } catch (err) {
    const message = err instanceof Error ? err.message : "Unknown upstream error";
    return NextResponse.json(
      {
        error: "Unable to reach Spring Boot orchestrator over Tailscale",
        upstream: upstreamUrl,
        detail: message,
      },
      { status: 502 },
    );
  }
}

export async function GET(
  request: NextRequest,
  context: { params: Promise<{ path: string[] }> },
): Promise<Response> {
  return proxy(request, context);
}

export async function POST(
  request: NextRequest,
  context: { params: Promise<{ path: string[] }> },
): Promise<Response> {
  return proxy(request, context);
}
