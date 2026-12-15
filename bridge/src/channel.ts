// Claude Code channel sessions (research preview, code.claude.com/docs/en/channels-reference):
// how a tablet ask reaches the user's main Claude Code session while it sits
// idle at the prompt, without any tool call under way.
//
// A stdio front (stdio.ts) whose client is a channel session opens one
// long-lived GET /channel?session=<id> on the owner of the port (mcp.ts
// handleChannel; this machine only), even in the owner itself, as MCP goes
// over the loopback too. The owner writes each ask for that session as one
// SSE event; the front turns it into a `notifications/claude/channel`
// JSON-RPC notification on its stdout. A stream that ends (the owner's
// client ended) is opened again after the front has claimed the port again,
// so a takeover keeps the pushes going.
//
// Which session gets a push (one rule, `target`): the open channel session
// that was active last, where active means it opened its stream or sent an
// MCP request (every POST /mcp from a front carries X-OpenUI-Session). So
// with two Claude Code sessions on the channel, the one that last called a
// tool of this server (or connected last) answers the tablet.
//
// Claude Code does not acknowledge a channel notification, and drops it
// silently when the session did not load the server as a channel. So a
// front opens its stream only when its client is a channel session
// (stdio.ts channelSession: the launching `claude` command line names
// --dangerously-load-development-channels with a server: entry, or
// BRIDGE_CHANNEL=on).

/** The JSON-RPC method of a channel event (Claude Code's extension). */
export const CHANNEL_METHOD = "notifications/claude/channel";

/** The experimental capability that makes Claude Code register a server as a channel. */
export const CHANNEL_CAPABILITY = "claude/channel";

/** The HTTP route of the owner→front stream. */
export const CHANNEL_PATH = "/channel";

/** The header that names a front's session on each POST /mcp. */
export const SESSION_HEADER = "x-openui-session";

/** A session id as a front makes it (crypto.randomUUID) and the owner accepts it. */
export const SESSION_ID = /^[A-Za-z0-9-]{1,64}$/;

/** One channel event: the body of the <channel> tag, and its attributes (keys: letters, digits, underscores). */
export interface ChannelEvent {
  content: string;
  meta: Record<string, string>;
}

/** An open channel session; `deliver` writes one item to its stream and says whether it could. */
interface Session<T> {
  id: string;
  /** When it opened its stream, or last sent an MCP request (Date.now()). */
  activeAt: number;
  /** Opening order, to break a tie of activeAt. */
  seq: number;
  deliver: (item: T) => boolean;
}

/** The open channel sessions of the owner, and the rule that picks one (see the top of the file). */
export class Channels<T> {
  private readonly sessions = new Map<string, Session<T>>();
  private seq = 0;

  /** How many sessions have their stream open. */
  get size(): number {
    return this.sessions.size;
  }

  /** A session opened its stream (again: the new stream replaces the old). Returns the function that closes it. */
  open(id: string, deliver: (item: T) => boolean): () => void {
    const s: Session<T> = { id, activeAt: Date.now(), seq: ++this.seq, deliver };
    this.sessions.set(id, s);
    return () => {
      if (this.sessions.get(id) === s) this.sessions.delete(id);
    };
  }

  /** Session `id` sent an MCP request. */
  touch(id: string): void {
    const s = this.sessions.get(id);
    if (s) {
      s.activeAt = Date.now();
      s.seq = ++this.seq;
    }
  }

  /** The session that gets the next push: the one active last (the only rule for that). */
  target(): { id: string; deliver: (item: T) => boolean } | undefined {
    let best: Session<T> | undefined;
    for (const s of this.sessions.values()) {
      if (!best || s.activeAt > best.activeAt || (s.activeAt === best.activeAt && s.seq > best.seq)) best = s;
    }
    return best;
  }
}
