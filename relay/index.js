import { DurableObject } from "cloudflare:workers";

// Joins two outgoing connections: the iPhone's request becomes the answer to a question the Pixel is already holding
// open. Bodies stream straight through. Nothing is stored or logged, and everything is encrypted with a key that only
// the two phones have.
export default {
  async fetch(request, env) {
    const given = new TextEncoder().encode(request.headers.get("Authorization") ?? "");
    const wanted = new TextEncoder().encode(`Bearer ${env.RELAY_KEY}`);
    if (!env.RELAY_KEY || given.length !== wanted.length || !crypto.subtle.timingSafeEqual(given, wanted)) return new Response("refused", { status: 401 });
    return env.BRIDGE.get(env.BRIDGE.idFromName("bridge"), { locationHint: "weur" }).fetch(request);
  },
};

const HOLD = 50_000; // how long the Pixel's question stays open
const FIND = 20_000; // how long the iPhone waits for the Pixel to ask
const ACK = 10_000; // the Pixel confirms at once; if not, that open question belonged to a dead connection
const ANSWER = 600_000;

export class Bridge extends DurableObject {
  asking = []; // the Pixel's open questions
  calls = new Map(); // iPhone requests waiting for an answer
  acks = new Map();

  async fetch(request) {
    const { pathname } = new URL(request.url);
    if (pathname === "/pull") return this.pull(request.headers.get("X-Session") ?? "");
    if (pathname === "/send") return this.send(request);
    if (pathname.startsWith("/answer/")) {
      const call = this.calls.get(pathname.slice(8));
      const body = await request.arrayBuffer();
      if (!call) return new Response("gone", { status: 404 });
      call(new Response(body, { headers: { "X-From": "pixel" } }));
      return new Response("ok");
    }
    // The upload broke off, so there will be no answer.
    if (pathname.startsWith("/broke/")) { this.calls.get(pathname.slice(7))?.(new Response("the upload broke off", { status: 504 })); return new Response("ok"); }
    if (pathname.startsWith("/ack/")) { this.acks.get(pathname.slice(5))?.(); return new Response("ok"); }
    return new Response("not found", { status: 404 });
  }

  pull(session) {
    // A restarted Pixel app has a new session; questions left over from the old one would swallow uploads.
    // Nobody will answer what the old one was busy with either.
    if (session !== this.session) {
      this.session = session;
      for (const old of [...this.asking]) old(new Response(null, { status: 204 }));
      for (const call of [...this.calls.values()]) call(new Response("the Pixel started again", { status: 504 }));
    }
    return new Promise((resolve) => {
      const ask = (response) => {
        clearTimeout(timer);
        this.asking = this.asking.filter((a) => a !== ask);
        resolve(response);
      };
      const timer = setTimeout(() => ask(new Response(null, { status: 204 })), HOLD);
      this.asking.push(ask);
    });
  }

  async send(request) {
    const until = Date.now() + FIND;
    while (!this.asking.length && Date.now() < until) await new Promise((r) => setTimeout(r, 200));
    const ask = this.asking.shift();
    if (!ask) return new Response("the Pixel is not connected", { status: 504 });
    const id = crypto.randomUUID();
    const answer = new Promise((resolve) => {
      const silent = () => resolve(new Response("no answer from the Pixel", { status: 504 }));
      let timer = setTimeout(silent, ACK);
      this.acks.set(id, () => { clearTimeout(timer); timer = setTimeout(silent, ANSWER); });
      this.calls.set(id, (r) => { clearTimeout(timer); resolve(r); });
    });
    ask(new Response(request.body, { headers: { "X-Id": id, "X-Call": request.headers.get("X-Call") ?? "", "Content-Type": "application/octet-stream" } }));
    try { return await answer; } finally { this.calls.delete(id); this.acks.delete(id); }
  }
}
