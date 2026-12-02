import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, type ChildProcessByStdio } from 'node:child_process';
import type { Readable, Writable } from 'node:stream';

const MAX_HEADER_BYTES = 2 * 1024 * 1024;
const MAX_PAYLOAD_BYTES = 64 * 1024 * 1024;
const DEFAULT_IDLE_TIMEOUT_MS = 120_000;
const DEFAULT_REQUEST_TIMEOUT_MS = 45_000;

export interface TeraWorkerResponse {
  id: number;
  ok: boolean;
  error?: string;
  loaded?: boolean;
  sampleRate?: number;
  sampleCount?: number;
  audioSeconds?: number;
  synthSeconds?: number;
  timings?: {
    totalSeconds: number;
    ttsModelsSeconds: number;
    accentorSeconds: number;
    warmUpSeconds: number;
  };
}

export interface ResolveTeraBinaryOptions {
  env?: NodeJS.ProcessEnv;
  home?: string;
  repoRoot?: string;
}

export function resolveWimmTeraBinary(opts: ResolveTeraBinaryOptions = {}): string | null {
  const env = opts.env ?? process.env;
  const disabled = (env.WIMM_TERA_IN_PROCESS || '').trim().toLowerCase();
  if (disabled === '1' || disabled === 'true' || disabled === 'yes') {
    return null;
  }

  const home = opts.home ?? os.homedir();
  const repoRoot = opts.repoRoot ?? path.resolve(process.cwd(), '../..');
  const explicit = (env.WIMM_TERA_HELPER || '').trim();
  if (explicit) {
    return isExecutableFile(explicit) ? path.resolve(explicit) : null;
  }

  const candidates = [
    path.join(home, '.local', 'share', 'wimm', 'WimmTera'),
    path.join(repoRoot, '.build', 'arm64-apple-macosx', 'release', 'WimmTera'),
    path.join(repoRoot, '.build', 'release', 'WimmTera'),
  ];
  for (const candidate of candidates) {
    if (isExecutableFile(candidate)) {
      return candidate;
    }
  }
  return null;
}

function isExecutableFile(filePath: string): boolean {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

interface PendingFrameWaiter {
  resolve: (result: { response: TeraWorkerResponse; payload: Buffer }) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}

interface WorkerSession {
  proc: ChildProcessByStdio<Writable, Readable, null>;
  buffer: Buffer;
  waiter: PendingFrameWaiter | null;
  closed: boolean;
}

export interface TeraWorkerClientOptions {
  binaryProvider?: () => string | null;
  idleTimeoutMs?: number;
  requestTimeoutMs?: number;
}

/**
 * Persistent client for the standalone `WimmTera serve` helper process.
 *
 * Keeps TeraTTSv2's Core ML models resident across document read-aloud chunks so
 * each chunk takes pure synthesis time (~0.3–0.6 s) instead of respawning a process
 * and reloading 215 MB of models (~6 s), then shuts the helper down after idle timeout
 * so 0 MB of model memory is held when unused.
 */
export class TeraWorkerClient {
  private readonly binaryProvider: () => string | null;
  private readonly idleTimeoutMs: number;
  private readonly requestTimeoutMs: number;
  private session: WorkerSession | null = null;
  private idleTimer: NodeJS.Timeout | null = null;
  private nextId = 1;
  private queue: Promise<unknown> = Promise.resolve();
  private exitHookRegistered = false;

  constructor(opts: TeraWorkerClientOptions = {}) {
    this.binaryProvider = opts.binaryProvider ?? (() => resolveWimmTeraBinary());
    this.idleTimeoutMs = opts.idleTimeoutMs ?? DEFAULT_IDLE_TIMEOUT_MS;
    this.requestTimeoutMs = opts.requestTimeoutMs ?? DEFAULT_REQUEST_TIMEOUT_MS;
  }

  isAvailable(): boolean {
    return this.binaryProvider() !== null;
  }

  async synthesizeToWav(opts: {
    text: string;
    voice: string;
    speed: number;
    outPath: string;
    seed?: number;
    modelDir?: string;
    timeoutMs?: number;
  }): Promise<TeraWorkerResponse> {
    return this.enqueue(async () => {
      return this.sendWithRetry(
        {
          op: 'synthesize',
          text: opts.text,
          voice: opts.voice,
          speed: opts.speed,
          seed: opts.seed ?? 1234,
          outPath: opts.outPath,
          modelDir: opts.modelDir,
          qos: 'default',
        },
        opts.timeoutMs ?? this.requestTimeoutMs,
      );
    });
  }

  shutdown(): void {
    this.clearIdleTimer();
    const s = this.session;
    this.session = null;
    if (!s) return;
    s.closed = true;
    if (s.waiter) {
      clearTimeout(s.waiter.timer);
      const w = s.waiter;
      s.waiter = null;
      w.reject(new Error('WimmTera worker shut down'));
    }
    try {
      s.proc.stdin.end();
    } catch {
      // ignore
    }
    try {
      if (!s.proc.killed) s.proc.kill('SIGTERM');
    } catch {
      // ignore
    }
  }

  private enqueue<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.queue.then(fn, fn);
    this.queue = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  private async sendWithRetry(
    payload: Record<string, unknown>,
    timeoutMs: number,
  ): Promise<TeraWorkerResponse> {
    this.clearIdleTimer();
    let lastErr: Error | null = null;

    for (let attempt = 0; attempt < 2; attempt++) {
      const session = this.ensureSession();
      const id = this.nextId++;
      const req = { ...payload, id };
      try {
        const { response } = await this.roundTrip(session, req, timeoutMs);
        if (response.id !== id) {
          this.shutdown();
          throw new Error('WimmTera response ID mismatch');
        }
        if (!response.ok) {
          this.scheduleIdleShutdown();
          throw new Error(response.error || 'WimmTera request failed');
        }
        this.scheduleIdleShutdown();
        return response;
      } catch (err: any) {
        const error = err instanceof Error ? err : new Error(String(err));
        const transportBroken = !this.session || this.session !== session || session.closed;
        if (transportBroken && attempt === 0) {
          this.shutdown();
          lastErr = error;
          continue;
        }
        if (transportBroken) {
          this.shutdown();
        } else {
          this.scheduleIdleShutdown();
        }
        throw error;
      }
    }
    throw lastErr ?? new Error('WimmTera helper unavailable');
  }

  private ensureSession(): WorkerSession {
    if (this.session && !this.session.closed && !this.session.proc.killed && this.session.proc.exitCode === null) {
      return this.session;
    }
    this.shutdown();
    const bin = this.binaryProvider();
    if (!bin) {
      throw new Error('WimmTera helper binary not found');
    }

    const proc = spawn(bin, ['serve'], {
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    const session: WorkerSession = {
      proc,
      buffer: Buffer.alloc(0),
      waiter: null,
      closed: false,
    };

    const failSession = (reason: string) => {
      session.closed = true;
      if (this.session === session) {
        this.session = null;
      }
      if (session.waiter) {
        clearTimeout(session.waiter.timer);
        const w = session.waiter;
        session.waiter = null;
        w.reject(new Error(reason));
      }
    };

    proc.stdout.on('data', (chunk: Buffer) => {
      session.buffer = session.buffer.length === 0 ? chunk : Buffer.concat([session.buffer, chunk]);
      this.tryDrainFrame(session);
    });
    proc.stdout.on('end', () => failSession('WimmTera helper closed stdout'));
    proc.stdout.on('error', (err) => failSession(`WimmTera stdout error: ${err.message}`));
    proc.stdin.on('error', (err) => failSession(`WimmTera stdin error: ${err.message}`));
    proc.on('error', (err) => failSession(`WimmTera spawn error: ${err.message}`));
    proc.on('exit', (code, signal) => {
      failSession(`WimmTera helper exited (code=${String(code)}, signal=${String(signal)})`);
    });

    if (!this.exitHookRegistered) {
      this.exitHookRegistered = true;
      process.once('exit', () => this.shutdown());
    }

    this.session = session;
    return session;
  }

  private roundTrip(
    session: WorkerSession,
    request: Record<string, unknown>,
    timeoutMs: number,
  ): Promise<{ response: TeraWorkerResponse; payload: Buffer }> {
    const jsonBytes = Buffer.from(JSON.stringify(request), 'utf8');
    if (jsonBytes.length > MAX_HEADER_BYTES) {
      return Promise.reject(new Error(`WimmTera request too large (${jsonBytes.length} bytes)`));
    }
    const header = Buffer.allocUnsafe(4);
    header.writeUInt32LE(jsonBytes.length, 0);
    const frame = Buffer.concat([header, jsonBytes]);

    return new Promise((resolve, reject) => {
      if (session.closed) {
        reject(new Error('WimmTera session already closed'));
        return;
      }
      const timer = setTimeout(() => {
        if (session.waiter) {
          session.waiter = null;
        }
        this.shutdown();
        reject(new Error(`WimmTera request timed out after ${timeoutMs} ms`));
      }, timeoutMs);
      timer.unref?.();

      session.waiter = { resolve, reject, timer };
      session.proc.stdin.write(frame, (err) => {
        if (err && session.waiter) {
          clearTimeout(session.waiter.timer);
          const w = session.waiter;
          session.waiter = null;
          session.closed = true;
          w.reject(err);
        }
      });
      this.tryDrainFrame(session);
    });
  }

  private tryDrainFrame(session: WorkerSession): void {
    const waiter = session.waiter;
    if (!waiter) return;
    if (session.buffer.length < 4) return;

    const headerLen = session.buffer.readUInt32LE(0);
    if (headerLen > MAX_HEADER_BYTES) {
      clearTimeout(waiter.timer);
      session.waiter = null;
      session.closed = true;
      this.shutdown();
      waiter.reject(new Error(`WimmTera response header too large (${headerLen} bytes)`));
      return;
    }
    if (session.buffer.length < 4 + headerLen + 4) return;

    const payloadLen = session.buffer.readUInt32LE(4 + headerLen);
    if (payloadLen > MAX_PAYLOAD_BYTES) {
      clearTimeout(waiter.timer);
      session.waiter = null;
      session.closed = true;
      this.shutdown();
      waiter.reject(new Error(`WimmTera response payload too large (${payloadLen} bytes)`));
      return;
    }
    const totalLen = 4 + headerLen + 4 + payloadLen;
    if (session.buffer.length < totalLen) return;

    const headerSlice = session.buffer.subarray(4, 4 + headerLen);
    const payload = Buffer.from(session.buffer.subarray(4 + headerLen + 4, totalLen));
    session.buffer = session.buffer.subarray(totalLen);

    clearTimeout(waiter.timer);
    session.waiter = null;
    try {
      const response = JSON.parse(headerSlice.toString('utf8')) as TeraWorkerResponse;
      waiter.resolve({ response, payload });
    } catch (err: any) {
      session.closed = true;
      this.shutdown();
      waiter.reject(new Error(`WimmTera invalid JSON response: ${err?.message || String(err)}`));
    }
  }

  private scheduleIdleShutdown(): void {
    this.clearIdleTimer();
    if (this.idleTimeoutMs <= 0) return;
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      this.shutdown();
    }, this.idleTimeoutMs);
    this.idleTimer.unref?.();
  }

  private clearIdleTimer(): void {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
  }
}

export const sharedTeraWorker = new TeraWorkerClient();
