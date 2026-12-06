const http = require('node:http');

const PRAYER_FIELDS = [
  ['imsak', ['imsak', 'fajr', 'imsakTime']],
  ['sunrise', ['sunrise', 'gunes', 'güneş', 'sunTime']],
  ['dhuhr', ['dhuhr', 'ogle', 'öğle', 'noon']],
  ['asr', ['asr', 'ikindi']],
  ['maghrib', ['maghrib', 'aksam', 'akşam']],
  ['isha', ['isha', 'yatsi', 'yatsı']],
];

function first(object, names) {
  if (!object || typeof object !== 'object') return undefined;
  const normalized = new Map(Object.entries(object).map(([key, value]) => [key.toLowerCase(), value]));
  for (const name of names) if (normalized.has(name.toLowerCase())) return normalized.get(name.toLowerCase());
}

function unwrap(value) {
  if (Array.isArray(value)) return value;
  if (!value || typeof value !== 'object') return value;
  return value.data ?? value.result ?? value.items ?? value;
}

function normalizeDate(value) {
  if (typeof value !== 'string') return '';
  const iso = value.match(/^(\d{4}-\d{2}-\d{2})/);
  if (iso) return iso[1];
  const turkish = value.match(/^(\d{1,2})[./](\d{1,2})[./](\d{4})/);
  if (!turkish) return '';
  return `${turkish[3]}-${turkish[2].padStart(2, '0')}-${turkish[1].padStart(2, '0')}`;
}

function normalizeLocation(raw, parentId = null) {
  const value = unwrap(raw);
  const id = first(value, ['id', '_id', 'cityId', 'stateId', 'value']);
  const name = first(value, ['name', 'text', 'title', 'cityName', 'stateName', 'englishName']);
  if (id == null || typeof name !== 'string' || !name.trim()) throw new Error('Invalid Diyanet location response');
  return { id: String(id), name: name.trim(), parentId: parentId == null ? null : String(parentId) };
}

function safeDiyanetEndpoint(path) {
  if (typeof path !== 'string') return 'unknown';
  const pathname = path.split('?')[0];
  if (pathname === '/Auth/Login') return '/Auth/Login';
  if (pathname.startsWith('/Auth/RefreshToken/')) return '/Auth/RefreshToken/{refreshToken}';
  if (pathname.startsWith('/api/v2/Place/States/')) return '/api/v2/Place/States/{countryId}';
  if (pathname.startsWith('/api/Place/States/')) return '/api/Place/States/{countryId}';
  if (pathname.startsWith('/api/v2/Place/Cities/')) return '/api/v2/Place/Cities/{stateId}';
  if (pathname.startsWith('/api/Place/Cities/')) return '/api/Place/Cities/{stateId}';
  if (pathname.startsWith('/api/PrayerTime/Daily/')) return '/api/PrayerTime/Daily/{cityId}';
  return 'unknown';
}

function safeUpstreamEndpoint(path) {
  if (typeof path !== 'string') return 'unknown';
  let pathname;
  try { pathname = new URL(path, 'https://upstream.invalid').pathname; }
  catch { return 'unknown'; }
  if (pathname === '/api/locations/countries') return pathname;
  if (pathname === '/api/locations/states') return pathname;
  if (pathname === '/api/locations/districts') return pathname;
  if (/^\/api\/prayer-times\/[^/]+\/range$/.test(pathname)) return '/api/prayer-times/{districtId}/range';
  return safeDiyanetEndpoint(pathname);
}

function normalizeSchedule(raw, districtId, requestedDate) {
  const unwrapped = unwrap(raw);
  const data = Array.isArray(unwrapped) ? unwrapped[0] : unwrapped;
  if (!data || typeof data !== 'object') throw new Error('Invalid Diyanet schedule response');
  const dateRaw = first(data, ['date', 'gregorianDate', 'miladiDate', 'miladiTarih', 'miladiTarihKisa', 'tarih']);
  const date = normalizeDate(dateRaw);
  if (date !== requestedDate) throw new Error('Diyanet schedule date did not match the requested date');
  const schedule = { districtId: String(districtId), date };
  for (const [field, aliases] of PRAYER_FIELDS) {
    const rawTime = first(data, aliases);
    const match = typeof rawTime === 'string' && rawTime.match(/(?:^|\s)(\d{1,2}:\d{2})(?::\d{2})?(?:\s|$)/);
    if (!match) throw new Error(`Diyanet response is missing a valid ${field} time`);
    const [hour, minute] = match[1].split(':').map(Number);
    if (hour > 23 || minute > 59) throw new Error(`Diyanet response contains invalid ${field} time`);
    schedule[field] = `${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}`;
  }
  return schedule;
}

function normalizeImsakiyemSchedule(raw, districtId, requestedDate) {
  const unwrapped = unwrap(raw);
  const entries = Array.isArray(unwrapped) ? unwrapped : [unwrapped];
  const data = entries.find(item => item && typeof item === 'object' && normalizeDate(first(item, ['date', 'tarih'])) === requestedDate);
  if (!data || typeof data !== 'object') throw new Error('Imsakiyem returned no schedule for the requested date');
  const times = data.times;
  if (!times || typeof times !== 'object') throw new Error('Invalid Imsakiyem schedule response');
  const schedule = { districtId: String(districtId), date: requestedDate };
  const aliases = { imsak: ['imsak'], sunrise: ['gunes', 'güneş', 'sunrise'], dhuhr: ['ogle', 'öğle', 'dhuhr'], asr: ['ikindi', 'asr'], maghrib: ['aksam', 'akşam', 'maghrib'], isha: ['yatsi', 'yatsı', 'isha'] };
  for (const [field, names] of Object.entries(aliases)) {
    const rawTime = first(times, names);
    const match = typeof rawTime === 'string' && rawTime.match(/^(\d{1,2}):(\d{2})(?::\d{2})?$/);
    if (!match) throw new Error(`Imsakiyem response is missing a valid ${field} time`);
    const hour = Number(match[1]);
    const minute = Number(match[2]);
    if (hour > 23 || minute > 59) throw new Error(`Imsakiyem response contains invalid ${field} time`);
    schedule[field] = `${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}`;
  }
  const meta = data.meta && typeof data.meta === 'object' ? data.meta : {};
  schedule.source = typeof meta.source === 'string' ? meta.source : null;
  schedule.copied_from = meta.copied_from ?? null;
  return schedule;
}

function datesInRange(startDate, endDate) {
  if (!validDate(startDate) || !validDate(endDate)) throw new Error('Range dates must be valid YYYY-MM-DD dates');
  const start = new Date(`${startDate}T00:00:00Z`);
  const end = new Date(`${endDate}T00:00:00Z`);
  if (end < start) throw new Error('Range endDate must not precede startDate');
  const dayCount = Math.floor((end - start) / 86_400_000) + 1;
  if (dayCount > 31) throw new Error('Prayer time range cannot exceed 31 days');
  return Array.from({ length: dayCount }, (_, index) => new Date(start.getTime() + index * 86_400_000).toISOString().slice(0, 10));
}

function normalizeImsakiyemScheduleRange(raw, districtId, startDate, endDate) {
  const allowed = new Set(datesInRange(startDate, endDate));
  const result = unwrap(raw);
  if (!Array.isArray(result)) throw new Error('Invalid Imsakiyem schedule range response');
  const byDate = new Map();
  for (const item of result) {
    const date = normalizeDate(first(item, ['date', 'tarih']));
    if (!allowed.has(date) || byDate.has(date)) continue;
    byDate.set(date, normalizeImsakiyemSchedule(item, districtId, date));
  }
  return [...byDate.values()].sort((a, b) => a.date.localeCompare(b.date));
}

function imsakiyemConfiguration(env = process.env) {
  const parsed = new URL(env.IMSAKIYEM_BASE_URL || 'https://ezanvakti.imsakiyem.com');
  if (parsed.protocol !== 'https:') throw new Error('IMSAKIYEM_BASE_URL must use HTTPS');
  return { baseUrl: parsed.toString().replace(/\/$/, ''), timeoutMs: Number(env.REQUEST_TIMEOUT_MS || 10000), countryId: env.IMSAKIYEM_COUNTRY_ID || '2' };
}

function prayerProvider(env = process.env) {
  return env.PRAYER_PROVIDER === 'imsakiyem' ? 'imsakiyem' : 'diyanet';
}

function createImsakiyemClient(config, fetchImpl = fetch) {
  function annotateFailure(error, path, stage, observedStatus = null) {
    const safeError = error instanceof Error ? error : new Error('Imsakiyem upstream request failed');
    safeError.upstreamEndpoint = safeUpstreamEndpoint(path);
    safeError.failureStage = stage;
    safeError.upstreamStatus = Number.isInteger(safeError.status) ? safeError.status : observedStatus;
    return safeError;
  }

  async function get(path) {
    let response;
    try {
      response = await fetchImpl(`${config.baseUrl}${path}`, {
        method: 'GET',
        headers: { Accept: 'application/json' },
        redirect: 'error',
        signal: AbortSignal.timeout(config.timeoutMs),
      });
    } catch (error) {
      throw annotateFailure(error, path, error?.name === 'TimeoutError' || error?.name === 'AbortError' ? 'upstream_timeout' : 'upstream_transport');
    }
    if (!response.ok) {
      throw annotateFailure(Object.assign(new Error('Imsakiyem upstream returned an HTTP error'), { name: 'UpstreamHttpError', status: response.status }), path, 'upstream_http', response.status);
    }
    try { return await response.json(); }
    catch (error) { throw annotateFailure(error, path, 'upstream_response', response.status); }
  }

  async function locations(path, parentId) {
    const raw = await get(path);
    const result = unwrap(raw);
    if (!Array.isArray(result)) {
      throw annotateFailure(new Error('Invalid Imsakiyem location list'), path, 'upstream_schema', 200);
    }
    try { return result.map(item => normalizeLocation(item, parentId)); }
    catch (error) { throw annotateFailure(error, path, 'location_normalization', 200); }
  }
  return {
    countries: async () => locations('/api/locations/countries', null),
    cities: async () => locations(`/api/locations/states?countryId=${encodeURIComponent(config.countryId)}`, config.countryId),
    districts: async stateId => locations(`/api/locations/districts?stateId=${encodeURIComponent(stateId)}`, stateId),
    async daily(districtId, date) {
      return normalizeImsakiyemSchedule(await get(`/api/prayer-times/${encodeURIComponent(districtId)}/range?startDate=${encodeURIComponent(date)}&endDate=${encodeURIComponent(date)}`), districtId, date);
    },
    async range(districtId, startDate, endDate) {
      const path = `/api/prayer-times/${encodeURIComponent(districtId)}/range?startDate=${encodeURIComponent(startDate)}&endDate=${encodeURIComponent(endDate)}`;
      try { return normalizeImsakiyemScheduleRange(await get(path), districtId, startDate, endDate); }
      catch (error) {
        if (!error.upstreamEndpoint) annotateFailure(error, path, 'schedule_normalization', 200);
        throw error;
      }
    },
  };
}

function configuration(env = process.env) {
  const base = env.DIYANET_BASE_URL;
  if (!base) throw new Error('DIYANET_BASE_URL is required');
  const parsed = new URL(base);
  if (parsed.protocol !== 'https:') throw new Error('DIYANET_BASE_URL must use HTTPS');
  if (!env.DIYANET_USERNAME || !env.DIYANET_PASSWORD) throw new Error('Diyanet server credentials are not configured');
  return {
    baseUrl: parsed.toString().replace(/\/$/, ''),
    username: env.DIYANET_USERNAME,
    password: env.DIYANET_PASSWORD,
    countryId: env.DIYANET_COUNTRY_ID || null,
    timeoutMs: Number(env.REQUEST_TIMEOUT_MS || 10000),
  };
}

function createDiyanetClient(config, fetchImpl = fetch) {
  let token;
  let tokenExpiresAt = 0;
  let refreshToken;
  let lastProvinceCounts = null;

  function annotateFailure(error, path, stage, observedStatus = null) {
    if (error && typeof error === 'object') {
      error.upstreamEndpoint = safeDiyanetEndpoint(path);
      error.failureStage = stage;
      error.upstreamStatus = Number.isInteger(error.status) ? error.status : observedStatus;
    }
    return error;
  }

  async function request(path, options = {}) {
    const canRetry = !options.method || options.method.toUpperCase() === 'GET';
    const maxRetries = canRetry ? 2 : 0;
    for (let attempt = 0; ; attempt++) {
      let observedStatus = null;
      try {
        const response = await fetchImpl(`${config.baseUrl}${path}`, {
          ...options,
          redirect: 'error',
          signal: AbortSignal.timeout(config.timeoutMs),
          headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), ...options.headers },
        });
        observedStatus = response.status;
        if (!response.ok) {
          const retryableStatus = [502, 503, 504].includes(response.status);
          if (canRetry && retryableStatus && attempt < maxRetries) {
            await new Promise(resolve => setTimeout(resolve, 300 * (attempt + 1)));
            continue;
          }
          throw Object.assign(new Error(`Diyanet upstream returned ${response.status}`), { name: 'UpstreamHttpError', status: response.status });
        }
        return response.status === 204 ? null : response.json();
      } catch (error) {
        const retryableNetworkError = error.name === 'TypeError' || error.name === 'TimeoutError' || error.name === 'AbortError';
        if (!canRetry || !retryableNetworkError || attempt >= maxRetries) {
          throw annotateFailure(error, path, error.status ? 'upstream_http' : observedStatus ? 'upstream_response' : 'upstream_transport', observedStatus);
        }
        await new Promise(resolve => setTimeout(resolve, 300 * (attempt + 1)));
      }
    }
  }

  async function authenticate() {
    if (token && Date.now() < tokenExpiresAt) return;
    const response = await request('/Auth/Login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ email: config.username, password: config.password }),
    });
    const data = unwrap(response);
    const accessToken = first(data, ['accessToken', 'token', 'jwt']);
    if (typeof accessToken !== 'string' || !accessToken) throw new Error('Diyanet authentication response contained no access token');
    token = accessToken;
    refreshToken = first(data, ['refreshToken', 'refresh_token']) || refreshToken;
    tokenExpiresAt = Date.now() + 40 * 60 * 1000;
  }

  async function renewToken() {
    if (!refreshToken) return authenticate();
    try {
      const response = await request(`/Auth/RefreshToken/${encodeURIComponent(refreshToken)}`);
      const data = unwrap(response);
      const accessToken = first(data, ['accessToken', 'token', 'jwt']);
      if (typeof accessToken !== 'string' || !accessToken) throw new Error('Diyanet refresh response contained no access token');
      token = accessToken;
      refreshToken = first(data, ['refreshToken', 'refresh_token']) || refreshToken;
      tokenExpiresAt = Date.now() + 40 * 60 * 1000;
    } catch {
      token = undefined;
      refreshToken = undefined;
      await authenticate();
    }
  }

  async function authenticated(path, options) {
    if (token && Date.now() >= tokenExpiresAt) await renewToken();
    else await authenticate();
    try { return await request(path, options); }
    catch (error) {
      if (error.status !== 401) throw error;
      token = undefined;
      await authenticate();
      return request(path, options);
    }
  }

  return {
    async countries() {
      const data = unwrap(await authenticated('/api/v2/Place/Countries'));
      if (!Array.isArray(data)) throw new Error('Invalid Diyanet country list');
      return data.map(item => ({
        ...normalizeLocation(item),
        code: first(item, ['code', 'countryCode', 'isoCode', 'iso2']) ?? null,
      }));
    },
    async cities() {
      if (!config.countryId) throw new Error('DIYANET_COUNTRY_ID is not configured');
      const endpoint = `/api/v2/Place/States/${encodeURIComponent(config.countryId)}`;
      let data;
      try { data = unwrap(await authenticated(endpoint)); }
      catch (error) {
        if (!error.upstreamEndpoint) throw annotateFailure(error, endpoint, 'authentication', null);
        throw error;
      }
      if (!Array.isArray(data)) throw annotateFailure(new Error('Invalid Diyanet city list'), endpoint, 'upstream_schema', 200);
      let locations;
      try { locations = data.map(item => normalizeLocation(item, config.countryId)); }
      catch (error) { throw annotateFailure(error, endpoint, 'location_normalization', 200); }
      lastProvinceCounts = { upstream: data.length, normalized: locations.length };
      return locations;
    },
    get provinceCounts() { return lastProvinceCounts; },
    async districts(cityId) {
      const endpoint = `/api/v2/Place/Cities/${encodeURIComponent(cityId)}`;
      let data;
      try { data = unwrap(await authenticated(endpoint)); }
      catch (error) {
        if (!error.upstreamEndpoint) throw annotateFailure(error, endpoint, 'authentication', null);
        throw error;
      }
      if (!Array.isArray(data)) throw annotateFailure(new Error('Invalid Diyanet district list'), endpoint, 'upstream_schema', 200);
      try { return data.map(item => normalizeLocation(item, cityId)); }
      catch (error) { throw annotateFailure(error, endpoint, 'location_normalization', 200); }
    },
    async daily(districtId, date) {
      const data = await authenticated(`/api/PrayerTime/Daily/${encodeURIComponent(districtId)}`);
      const schedules = Array.isArray(data) ? data : data?.data ?? data?.result ?? [data];
      const day = schedules.find(item => {
        const rawDate = first(item, ['date', 'gregorianDate', 'miladiDate', 'miladiTarih', 'miladiTarihKisa', 'tarih']);
        return normalizeDate(rawDate) === date;
      });
      if (!day) throw new Error('Diyanet returned no schedule for the requested date');
      return normalizeSchedule(day, districtId, date);
    },
    async range(districtId, startDate, endDate) {
      const dates = datesInRange(startDate, endDate);
      const data = await authenticated(`/api/PrayerTime/Daily/${encodeURIComponent(districtId)}`);
      const schedules = Array.isArray(data) ? data : data?.data ?? data?.result ?? [data];
      return dates.map(date => {
        const day = schedules.find(item => normalizeDate(first(item, ['date', 'gregorianDate', 'miladiDate', 'miladiTarih', 'miladiTarihKisa', 'tarih'])) === date);
        if (!day) throw new Error(`Diyanet returned no schedule for ${date}`);
        return normalizeSchedule(day, districtId, date);
      });
    },
  };
}

function validDate(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const parsed = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(parsed.valueOf()) && parsed.toISOString().slice(0, 10) === value;
}

function createServer({ client, env = process.env }) {
  const hits = new Map();
  return http.createServer(async (req, res) => {
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    res.setHeader('Cache-Control', 'no-store');
    const url = new URL(req.url, 'http://localhost');
    // Railway probes this route directly during startup, outside the public HTTPS edge.
    if (req.method === 'GET' && url.pathname === '/health') return send(res, 200, { status: 'ok' });
    const forwardedProto = req.headers['x-forwarded-proto'];
    if (env.NODE_ENV === 'production' && forwardedProto !== 'https') return send(res, 400, { error: 'HTTPS is required' });
    const ip = req.socket.remoteAddress || 'unknown';
    const now = Date.now();
    const windowStart = hits.get(ip)?.start ?? now;
    const entry = hits.get(ip);
    if (now - windowStart > 60_000) hits.set(ip, { start: now, count: 1 });
    else if (entry && entry.count >= 60) return send(res, 429, { error: 'Too many requests' });
    else hits.set(ip, { start: windowStart, count: (entry?.count ?? 0) + 1 });

    try {
      if (req.method === 'GET' && url.pathname === '/v1/locations/countries') return send(res, 200, await client.countries());
      if (req.method === 'GET' && url.pathname === '/v1/locations/cities') {
        const locations = await client.cities();
        const headers = {};
        if (env.DIYANET_DIAGNOSTICS === '1' && client.provinceCounts) {
          headers['X-Diyanet-States-Upstream-Count'] = String(client.provinceCounts.upstream);
          headers['X-Proxy-States-Normalized-Count'] = String(client.provinceCounts.normalized);
        }
        return send(res, 200, locations, headers);
      }
      const districts = url.pathname.match(/^\/v1\/locations\/cities\/([^/]+)\/districts$/);
      if (req.method === 'GET' && districts) {
        const id = decodeURIComponent(districts[1]);
        if (!id || id.length > 64) return send(res, 400, { error: 'Invalid cityId' });
        return send(res, 200, await client.districts(id));
      }
      const daily = url.pathname.match(/^\/v1\/prayer-times\/([^/]+)\/daily$/);
      if (req.method === 'GET' && daily) {
        const id = decodeURIComponent(daily[1]);
        const date = url.searchParams.get('date');
        if (!id || id.length > 64) return send(res, 400, { error: 'Invalid districtId' });
        if (!validDate(date)) return send(res, 400, { error: 'date must be a valid YYYY-MM-DD date' });
        return send(res, 200, await client.daily(id, date));
      }
      const range = url.pathname.match(/^\/v1\/prayer-times\/([^/]+)\/range$/);
      if (req.method === 'GET' && range) {
        const id = decodeURIComponent(range[1]);
        const startDate = url.searchParams.get('startDate');
        const endDate = url.searchParams.get('endDate');
        if (!id || id.length > 64) return send(res, 400, { error: 'Invalid districtId' });
        try { datesInRange(startDate, endDate); }
        catch (error) { return send(res, 400, { error: error.message }); }
        return send(res, 200, await client.range(id, startDate, endDate));
      }
      return send(res, 404, { error: 'Not found' });
    } catch (error) {
      const status = error.status === 401 || error.status === 403 ? 502 : error.status === 429 ? 503 : 502;
      const timestamp = new Date().toISOString();
      const errorType = /^[A-Za-z][A-Za-z0-9]*$/.test(error.name || '') ? error.name : 'Error';
      const endpoint = safeUpstreamEndpoint(error.upstreamEndpoint);
      const failureStage = typeof error.failureStage === 'string' ? error.failureStage : 'proxy';
      const upstreamStatus = Number.isInteger(error.upstreamStatus) ? error.upstreamStatus : null;
      const route = req.method === 'GET' && req.url.split('?')[0] === '/v1/locations/cities'
        ? 'GET /v1/locations/cities'
        : req.method === 'GET' && /^\/v1\/locations\/cities\/[^/]+\/districts$/.test(req.url.split('?')[0])
          ? 'GET /v1/locations/cities/{cityId}/districts'
          : req.method === 'GET' && /^\/v1\/prayer-times\/[^/]+\/daily$/.test(req.url.split('?')[0])
            ? 'GET /v1/prayer-times/{districtId}/daily'
            : req.method === 'GET' && /^\/v1\/prayer-times\/[^/]+\/range$/.test(req.url.split('?')[0])
              ? 'GET /v1/prayer-times/{districtId}/range'
            : 'GET /v1/other';
      const safeLog = { event: 'proxy_upstream_failure', timestamp, route, endpoint, failureStage, upstreamStatus, errorType };
      console.error(JSON.stringify(safeLog));
      const headers = {};
      if (env.DIYANET_DIAGNOSTICS === '1') {
        headers['X-Proxy-Failure-Time'] = timestamp;
        headers['X-Proxy-Failure-Stage'] = failureStage;
        headers['X-Proxy-Error-Type'] = errorType;
        headers['X-Upstream-Endpoint'] = endpoint;
        headers['X-Upstream-Status'] = upstreamStatus == null ? '' : String(upstreamStatus);
        headers['X-Diyanet-Endpoint'] = endpoint;
        if (upstreamStatus != null) headers['X-Diyanet-Upstream-Status'] = String(upstreamStatus);
      }
      return send(res, status, { error: 'Prayer service is temporarily unavailable', code: 'UPSTREAM_UNAVAILABLE' }, headers);
    }
  });
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, headers);
  res.end(JSON.stringify(body));
}

function installGracefulShutdown(server, processLike = process) {
  let shuttingDown = false;
  const shutdown = signal => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(JSON.stringify({ event: 'server_shutdown_started', signal }));
    const forceClose = setTimeout(() => {
      console.error(JSON.stringify({ event: 'server_shutdown_timeout' }));
      server.closeAllConnections?.();
    }, 10_000);
    forceClose.unref();
    server.close(error => {
      clearTimeout(forceClose);
      if (error) {
        console.error(JSON.stringify({ event: 'server_shutdown_error' }));
        processLike.exitCode = 1;
        return;
      }
      console.log(JSON.stringify({ event: 'server_shutdown_complete' }));
    });
  };
  processLike.once('SIGTERM', () => shutdown('SIGTERM'));
  processLike.once('SIGINT', () => shutdown('SIGINT'));
  server.on('error', error => {
    const code = typeof error.code === 'string' && /^[A-Z0-9_]+$/.test(error.code) ? error.code : 'UNKNOWN';
    console.error(JSON.stringify({ event: 'server_error', code }));
    processLike.exitCode = 1;
  });
}

if (require.main === module) {
  let client;
  try {
    client = prayerProvider(process.env) === 'imsakiyem'
      ? createImsakiyemClient(imsakiyemConfiguration())
      : createDiyanetClient(configuration());
  }
  catch {
   catch (error) {
  console.error(JSON.stringify({
    event: 'configuration_error',
    code: 'INVALID_SERVER_CONFIGURATION',
    reason: error instanceof Error ? error.message : 'Unknown error'
  }));
  process.exit(1);catch (error) {
  console.error(JSON.stringify({
    event: 'configuration_error',
    code: 'INVALID_SERVER_CONFIGURATION',
    reason: error instanceof Error ? error.message : 'Unknown error'
  }));
  process.exit(1);
}
  const server = createServer({ client });
  const port = Number(process.env.PORT || 8080);
  const host = process.env.HOST || '127.0.0.1';
  server.listen(port, host, () => console.log(JSON.stringify({ event: 'server_listening', host, port })));
  installGracefulShutdown(server);
}

module.exports = { configuration, createDiyanetClient, createImsakiyemClient, createServer, datesInRange, imsakiyemConfiguration, installGracefulShutdown, normalizeDate, normalizeImsakiyemSchedule, normalizeImsakiyemScheduleRange, normalizeLocation, normalizeSchedule, prayerProvider, validDate };
