import querystring from 'querystring';

const headerNames = ['authorization', 'api-key', 'x-api-key', 'ocp-apim-subscription-key'];
const queryNames = headerNames.concat(['subscription-key', 'access_token']);

function validValue(value) {
  return typeof value === 'string' && /^[\x21-\x7e]+$/.test(value) && !/[,|]/.test(value);
}

function credential(request) {
  try {
    const headers = request.rawHeadersIn.filter(header => headerNames.includes(header[0].toLowerCase()));
    const query = querystring.parse(request.variables.args || '', '&', '=', { maxKeys: 0 });
    const names = Object.keys(query).filter(name => queryNames.includes(name.toLowerCase()));
    if (headers.length + names.length !== 1) return 'invalid';
    if (names.length === 1) {
      return names[0].toLowerCase() === 'api-key' && validValue(query[names[0]]) ? 'query' : 'invalid';
    }
    const name = headers[0][0].toLowerCase();
    const value = headers[0][1];
    if (name === 'api-key' && validValue(value)) return 'header:' + value;
    if (name !== 'authorization') return 'invalid';
    const bearer = /^Bearer ([A-Za-z0-9._~+\/=-]+)$/i.exec(value);
    return bearer ? 'header:' + bearer[1] : 'invalid';
  } catch (error) {
    return 'invalid';
  }
}

const doneMarkerBytes = Buffer.byteLength('data: [DONE]\n\n');

function stripResponsesDone(request, data, flags) {
  const headers = request.headersOut || {};
  const contentType = String(headers['Content-Type'] || headers['content-type'] || '');
  const isResponsesStream = typeof request.uri === 'string' && request.uri.endsWith('/v1/responses') && contentType.toLowerCase().startsWith('text/event-stream');
  if (!isResponsesStream) {
    request.sendBuffer(data, flags);
    return;
  }

  const tail = request.responsesDoneTail || Buffer.alloc(0);
  const incoming = data ? Buffer.from(data) : Buffer.alloc(0);
  const combined = Buffer.concat([tail, incoming]);
  if (!flags || !flags.last) {
    const emittedLength = Math.max(0, combined.length - doneMarkerBytes);
    request.responsesDoneTail = combined.subarray(emittedLength);
    if (emittedLength > 0) {
      request.sendBuffer(combined.subarray(0, emittedLength), flags);
    }
    return;
  }

  request.responsesDoneTail = Buffer.alloc(0);
  const filtered = combined.toString().replace(/data: \[DONE\](?:\r?\n){2,}$/, '');
  request.sendBuffer(Buffer.from(filtered), flags);
}

export default { credential, stripResponsesDone };