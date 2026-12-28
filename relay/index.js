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
const AGAIN = 30_000; // how soon a waiting line asks the Pixel again after it said "not now"
const ACTIVE = 3; // older files on their way at once

export class Bridge extends DurableObject {
  asking = []; // the Pixel's open questions
  calls = new Map(); // iPhone requests waiting for an answer
  acks = new Map();
  // Older photos stay in line here, unread, until the Pixel wants them. To iOS that is an upload still in progress, so it
  // carries on by itself; an upload that is refused has to be started again by the app, which iOS allows only now and then.
  line = [];
  active = 0;
  moving = 0;
  choices = new Map();
  under = new Map(); // older files on their way, by name

  async fetch(request) {
    const { pathname } = new URL(request.url);
    if (pathname === "/pull") return this.pull(request.headers.get("X-Session") ?? "", request.headers.get("X-Older") === "1");
    if (pathname === "/send") return request.headers.get("X-Wait") && this.older ? this.wait(request) : this.send(request);
    if (pathname.startsWith("/go/")) { this.choices.get(pathname.slice(4))?.(true); return new Response("ok"); }
    if (pathname.startsWith("/wait/")) { this.choices.get(pathname.slice(6))?.(false); return new Response("ok"); }
    if (pathname.startsWith("/answer/")) {
      const call = this.calls.get(pathname.slice(8));
      const body = await request.arrayBuffer();
      if (!call) return new Response("gone", { status: 404 });
      call(new Response(body, { headers: { "X-From": "pixel" } }));
      return new Response("ok");
    }
    // The upload broke off, so there will be no answer: its place is free again.
    if (pathname.startsWith("/broke/")) { this.calls.get(pathname.slice(7))?.(new Response("the upload broke off", { status: 504 })); return new Response("ok"); }
    // The Pixel has this one already (an earlier copy got through), so the answer comes without sending it again.
    if (pathname.startsWith("/have/")) { const body = await request.arrayBuffer(); this.choices.get(pathname.slice(6))?.(new Response(body, { headers: { "X-From": "pixel" } })); return new Response("ok"); }
    if (pathname.startsWith("/ack/")) { this.acks.get(pathname.slice(5))?.(); return new Response("ok"); }
    return new Response("not found", { status: 404 });
  }

  pull(session, older) {
    this.older = older; // whether this Pixel app knows the question "may this one come now?"
    // A restarted Pixel app has a new session; questions left over from the old one would swallow uploads.
    // Nobody will answer what the old one was busy with either.
    if (session !== this.session) {
      this.session = session;
      for (const old of [...this.asking]) old(new Response(null, { status: 204 }));
      for (const call of [...this.calls.values()]) call(new Response("the Pixel started again", { status: 504 }));
    }
    this.move();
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

  wait(request) {
    return new Promise((resolve) => {
      // iOS gives up on a silent upload after about a minute and starts it again; the new one takes the old one's place.
      const name = request.headers.get("X-Wait"), call = { request, resolve, name };
      this.line = this.line.filter((c) => c.name !== name || c.resolve(new Response("replaced", { status: 499 })));
      this.under.get(name)?.(new Response("replaced", { status: 499 }));
      this.line.push(call);
      this.move();
    });
  }

  /** Lets the line move, one question at a time. A file that has to wait goes to the back, so it does not hold up the rest. */
  async move() {
    if (Date.now() - this.moving < 2 * AGAIN) return; // already moving; one that has shown no life for a minute is replaced
    const me = {}; this.mover = me; this.moving = Date.now();
    try {
      let no = 0;
      while (this.line.length && this.active < ACTIVE && this.mover === me) {
        this.moving = Date.now();
        const call = this.line.shift();
        const may = await this.may(call.request).catch(() => false);
        if (may instanceof Response) {
          no = 0; // read to its end and thrown away: an answer in the middle of an upload would look like a broken connection
          (call.request.body?.pipeTo(new WritableStream()) ?? Promise.resolve()).catch(() => {}).then(() => call.resolve(may));
        } else if (may) {
          no = 0; this.active++;
          Promise.race([new Promise((drop) => this.under.set(call.name, drop)), this.send(call.request)]).catch(() => new Response("the upload broke off", { status: 504 })).then(call.resolve).finally(() => { this.active--; if (this.under.get(call.name)) this.under.delete(call.name); this.move(); });
        } else {
          this.line.push(call);
          if (++no >= Math.min(ACTIVE, this.line.length)) { no = 0; await new Promise((r) => setTimeout(r, AGAIN)); }
        }
      }
    } finally { if (this.mover === me) this.moving = 0; }
  }

  /** Asks the Pixel without sending the file. */
  async may(request) {
    const ask = await this.find();
    if (!ask) return false;
    const id = crypto.randomUUID();
    try {
      return await new Promise((resolve) => {
        setTimeout(() => resolve(false), ACK);
        this.choices.set(id, resolve);
        ask(new Response(null, { headers: { "X-Id": id, "X-Ask": "1", "X-Call": request.headers.get("X-Call") ?? "" } }));
      });
    } finally { this.choices.delete(id); }
  }

  async find() {
    const until = Date.now() + FIND;
    while (!this.asking.length && Date.now() < until) await new Promise((r) => setTimeout(r, 200));
    return this.asking.shift();
  }

  async send(request) {
    const ask = await this.find();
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
