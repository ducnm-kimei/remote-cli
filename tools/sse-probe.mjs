#!/usr/bin/env node
import { setTimeout as sleep } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

// A frame may span UTF-8 chunks; SSE permits LF, CRLF, CR and multiple data lines.
export async function* parseSse(body) {
  const decoder = new TextDecoder();
  let buffer = '';
  let data = [];

  function* frames(final = false) {
    let boundary;
    while ((boundary = buffer.search(/[\r\n]/)) !== -1) {
      if (!final && buffer[boundary] === '\r' && boundary === buffer.length - 1) break;
      const line = buffer.slice(0, boundary);
      const separator = buffer[boundary] === '\r' && buffer[boundary + 1] === '\n' ? 2 : 1;
      buffer = buffer.slice(boundary + separator);
      if (line === '') {
        if (data.length) yield data.join('\n');
        data = [];
      } else if (line === 'data') {
        data.push('');
      } else if (line.startsWith('data:')) {
        data.push(line.slice(5).replace(/^ /, ''));
      }
    }
  }

  for await (const chunk of body) {
    buffer += decoder.decode(chunk, { stream: true });
    yield* frames();
  }
  buffer += decoder.decode();
  yield* frames(true);
  // An incomplete frame at EOF is discarded, as required by SSE.
}

function compact(value) {
  if (value === undefined || value === null) return '';
  const text = typeof value === 'string' ? value : JSON.stringify(value);
  const line = text.replace(/\s+/g, ' ').trim();
  return line.length > 120 ? `${line.slice(0, 117)}...` : line;
}

export function formatEvent(envelope, now = new Date()) {
  let event = envelope;
  while (event && !event.type && event.payload && typeof event.payload === 'object') {
    event = event.payload;
  }
  if (!event || typeof event.type !== 'string' || event.type === 'message.part.delta') return null;
  const properties = event.properties ?? {};
  const sessionID = properties.sessionID ?? properties.info?.sessionID ?? properties.part?.sessionID
    ?? (event.type.startsWith('session.') ? properties.info?.id : undefined);
  let summary;
  switch (event.type) {
    case 'session.created':
    case 'session.updated':
    case 'session.deleted':
      summary = properties.info?.title ?? properties.title;
      break;
    case 'session.status':
      summary = properties.status?.type ?? properties.status;
      if (properties.status?.message) summary += `: ${properties.status.message}`;
      break;
    case 'permission.asked':
      summary = properties.title ?? properties.permission ?? properties.patterns;
      break;
    case 'question.asked':
      summary = properties.questions?.map((question) => question.header ?? question.question).join('; ');
      break;
    case 'session.error':
      summary = properties.error?.data?.message ?? properties.error?.message ?? properties.error?.name;
      break;
    default:
      summary = properties.title ?? properties.info?.role ?? properties.part?.type
        ?? properties.reply ?? properties.message;
  }
  return [now.toTimeString().slice(0, 8), event.type, compact(sessionID), compact(summary)]
    .filter(Boolean).join('  ');
}

function options(args) {
  let url = 'http://127.0.0.1:4096';
  let raw = false;
  for (let index = 0; index < args.length; index += 1) {
    switch (args[index]) {
      case '--url':
        if (!args[index + 1] || args[index + 1].startsWith('--')) throw new Error('--url cần một URL.');
        url = args[++index];
        break;
      case '--raw': raw = true; break;
      case '--help':
      case '-h':
        console.log('Cách dùng: node tools/sse-probe.mjs [--url http://127.0.0.1:4096] [--raw]');
        return null;
      default: throw new Error(`Tham số không hợp lệ: ${args[index]}. Dùng --help.`);
    }
  }
  const endpoint = new URL(url);
  if (!['http:', 'https:'].includes(endpoint.protocol)) throw new Error('--url phải dùng HTTP hoặc HTTPS.');
  endpoint.pathname = `${endpoint.pathname.replace(/\/+$/, '')}/global/event`;
  endpoint.search = '';
  endpoint.hash = '';
  return { endpoint, raw };
}

async function main() {
  if (Number(process.versions.node.split('.')[0]) < 20) throw new Error('Cần Node.js 20 trở lên.');
  const config = options(process.argv.slice(2));
  if (!config) return;
  const controller = new AbortController();
  const stop = () => controller.abort();
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
  console.error(`Đang nghe ${config.endpoint}`);
  try {
    while (!controller.signal.aborted) {
      try {
        const response = await fetch(config.endpoint, {
          headers: { Accept: 'text/event-stream' },
          signal: controller.signal,
        });
        if (!response.ok) {
          await response.body?.cancel();
          throw new Error(`HTTP ${response.status}`);
        }
        if (!response.body) throw new Error('Phản hồi không có stream.');
        for await (const data of parseSse(response.body)) {
          let event;
          try {
            event = JSON.parse(data);
          } catch {
            console.error('Bỏ qua sự kiện không phải JSON hợp lệ.');
            continue;
          }
          if (config.raw) console.log(data);
          else {
            const line = formatEvent(event);
            if (line) console.log(line);
          }
        }
        if (!controller.signal.aborted) throw new Error('Luồng SSE đã đóng.');
      } catch (error) {
        if (controller.signal.aborted) break;
        console.error(`Mất kết nối (${error.message}). Kết nối lại sau 2s.`);
        try {
          await sleep(2000, undefined, { signal: controller.signal });
        } catch {
          break;
        }
      }
    }
  } finally {
    process.removeListener('SIGINT', stop);
    process.removeListener('SIGTERM', stop);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    console.error(`Lỗi: ${error.message}`);
    process.exitCode = 1;
  });
}
