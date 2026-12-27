// Local-only read-only extractor for DeepSeek Harness (.zstd) session logs.
// Reads UTF-8 file paths from stdin (one per line) and emits one compact JSON
// object per file to stdout containing only normalized token/model/provider rows.
import { readFileSync } from 'node:fs';
import { zstdDecompressSync } from 'node:zlib';

if (typeof zstdDecompressSync !== 'function') {
  process.exit(2);
}

const input = readFileSync(0, 'utf8');
const files = input.split(/\r?\n/).map(s => s.trim()).filter(Boolean);

// Decompress all concatenated Zstd frames (DSH appends streaming frames per turn).
function decompressAllFrames(buf) {
  const chunks = [];
  let offset = 0;
  while (offset < buf.length) {
    const res = zstdDecompressSync(buf.subarray(offset), { info: true });
    const consumed = res?.engine?.bytesWritten || 0;
    if (res?.buffer?.length) chunks.push(res.buffer);
    if (consumed <= 0) break;
    offset += consumed;
  }
  return chunks.length === 1 ? chunks[0] : Buffer.concat(chunks);
}

for (const filePath of files) {
  try {
    const raw = decompressAllFrames(readFileSync(filePath)).toString('utf8');
    const lines = raw.split(/\r?\n/);
    let curModel = '';
    let curProvider = '';
    const rows = [];

    for (const line of lines) {
      if (
        !line.includes('"assistant/message"') &&
        !line.includes('"user/message"') &&
        !line.includes('"model/selection"') &&
        !line.includes('"request/context"')
      ) {
        continue;
      }
      let o;
      try {
        o = JSON.parse(line);
      } catch {
        continue;
      }
      const t = o?.type;
      const d = o?.data;
      if (t === 'model/selection' || t === 'request/context') {
        if (d && typeof d === 'object') {
          if (typeof d.model === 'string' && d.model.trim()) curModel = d.model.trim();
          if (typeof d.provider === 'string' && d.provider.trim()) curProvider = d.provider.trim();
        }
        continue;
      }
      if (t === 'user/message') {
        const ts = Number(o?.time);
        if (Number.isFinite(ts) && ts > 0) {
          rows.push({
            t: ts,
            i: 0,
            c: 0,
            cw: 0,
            o: 0,
            calls: 0,
            u: 1,
            m: '',
            p: curProvider,
            id: o?.seq != null ? `u/${o.seq}` : null
          });
        }
        continue;
      }
      if (t === 'assistant/message') {
        const u = d?.usage;
        const ts = Number(o?.time);
        if (!u || typeof u !== 'object' || !Number.isFinite(ts) || ts <= 0) continue;
        const fresh = Math.max(0, Number(u.inputTokens) || 0);
        const cr = Math.max(0, Number(u.cacheReadTokens) || 0);
        const cw = Math.max(0, Number(u.cacheWriteTokens) || 0);
        const out = Math.max(0, Number(u.outputTokens) || 0);
        const tot = Number(u.totalTokens) || 0;
        const sumAll = fresh + cr + cw + out;
        // DSH logs fresh input separately from cacheRead/cacheWrite; guard inclusive fallback.
        const inTok = tot > 0 && fresh + out === tot && cr > 0 ? fresh : fresh + cr + cw;
        if (inTok + out <= 0) continue;
        rows.push({
          t: ts,
          i: inTok,
          c: cr,
          cw,
          o: out,
          calls: 1,
          u: 0,
          m: curModel,
          p: curProvider,
          id: o?.seq != null ? `a/${o.seq}` : null
        });
      }
    }
    process.stdout.write(JSON.stringify({ file: filePath, rows }) + '\n');
  } catch {
    process.stdout.write(JSON.stringify({ file: filePath, rows: [] }) + '\n');
  }
}
