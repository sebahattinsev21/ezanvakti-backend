const test = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { EventEmitter } = require('node:events');
const { once } = require('node:events');
const net = require('node:net');
const path = require('node:path');
const { configuration, createDiyanetClient, createImsakiyemClient, createServer, datesInRange, imsakiyemConfiguration, installGracefulShutdown, normalizeDate, normalizeImsakiyemSchedule, normalizeImsakiyemScheduleRange, normalizeLocation, normalizeSchedule, prayerProvider, validDate } = require('../src/server');

const validSchedule = {
  date: '2026-11-24', imsak: '06:10', sunrise: '07:35', dhuhr: '12:45',
  asr: '15:20', maghrib: '17:42', isha: '19:00',
};

test('requires HTTPS and server-only credentials in configuration', () => {
  assert.throws(() => configuration({ DIYANET_BASE_URL: 'http://example.test', DIYANET_USERNAME: 'u', DIYANET_PASSWORD: 'p', DIYANET_COUNTRY_ID: '1' }), /HTTPS/);
  assert.throws(() => configuration({ DIYANET_BASE_URL: 'https://example.test', DIYANET_COUNTRY_ID: '1' }), /credentials/);
});

test('keeps Diyanet as default and recognizes only the explicit Imsakiyem provider selector', () => {
  assert.equal(prayerProvider({}), 'diyanet');
  assert.equal(prayerProvider({ PRAYER_PROVIDER: 'diyanet' }), 'diyanet');
  assert.equal(prayerProvider({ PRAYER_PROVIDER: 'imsakiyem' }), 'imsakiyem');
  assert.equal(prayerProvider({ PRAYER_PROVIDER: 'unexpected' }), 'diyanet');
});

test('normalizes Diyanet location objects and preserves hierarchy', () => {
  assert.deepEqual(normalizeLocation({ Id: 16, Name: 'Bursa' }, '1'), { id: '16', name: 'Bursa', parentId: '1' });
  assert.deepEqual(normalizeLocation({ id: 520, name: 'Bursa', englishName: 'Bursa', country: { id: 2 } }, '2'), { id: '520', name: 'Bursa', parentId: '2' });
  assert.deepEqual(normalizeLocation({ id: 1612, englishName: 'Osmangazi', state: { id: 520 } }, '520'), { id: '1612', name: 'Osmangazi', parentId: '520' });
  assert.deepEqual(normalizeLocation({ _id: '520', name: 'Bursa', country_id: '2' }, '2'), { id: '520', name: 'Bursa', parentId: '2' });
  assert.throws(() => normalizeLocation({ id: 1 }), /Invalid Diyanet location/);
});

test('unwrap preserves every item in an items envelope', async () => {
  const config = { baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'u', password: 'p', countryId: '2', timeoutMs: 1000 };
  const states = Array.from({ length: 81 }, (_, index) => ({ id: index === 15 ? 520 : 1000 + index, name: index === 15 ? 'Bursa' : `İl ${index + 1}` }));
  const api = createDiyanetClient(config, async url => ({
    ok: true,
    status: 200,
    json: async () => url.endsWith('/Auth/Login')
      ? { data: { accessToken: 'test-token' } }
      : { items: states },
  }));

  const result = await api.cities();
  assert.equal(result.length, 81);
  assert.equal(result.find(city => city.name === 'Bursa').id, '520');
});

test('only returns a schedule when the date and all prayer times validate', () => {
  assert.deepEqual(normalizeSchedule(validSchedule, 'district-16', validSchedule.date), { districtId: 'district-16', ...validSchedule });
  assert.throws(() => normalizeSchedule(validSchedule, 'district-16', '2026-11-25'), /date did not match/);
  assert.throws(() => normalizeSchedule({ ...validSchedule, asr: '--:--' }, 'district-16', validSchedule.date), /valid asr/);
});

test('normalizes Imsakiyem range data and preserves source metadata', () => {
  const apiResponse = { data: [{ date: '2026-11-03', times: { imsak: '06:03', gunes: '07:28', ogle: '12:52', ikindi: '15:40', aksam: '18:07', yatsi: '19:26' }, meta: { source: 'Diyanet İşleri Başkanlığı', copied_from: 9335 } }] };
  assert.deepEqual(normalizeImsakiyemSchedule(apiResponse, '100026', '2026-11-03'), {
    districtId: '100026', date: '2026-11-03', imsak: '06:03', sunrise: '07:28', dhuhr: '12:52', asr: '15:40', maghrib: '18:07', isha: '19:26', source: 'Diyanet İşleri Başkanlığı', copied_from: 9335,
  });
  assert.throws(() => normalizeImsakiyemSchedule(apiResponse, '100026', '2026-11-04'), /no schedule/);
  for (const field of ['imsak', 'gunes', 'ogle', 'ikindi', 'aksam', 'yatsi']) {
    const missing = structuredClone(apiResponse);
    delete missing.data[0].times[field];
    assert.throws(() => normalizeImsakiyemSchedule(missing, '100026', '2026-11-03'), /missing a valid/);
  }
  assert.throws(() => normalizeImsakiyemSchedule({ data: [{ ...apiResponse.data[0], date: '2026-11-04' }] }, '100026', '2026-11-03'), /no schedule/);
  const invalidTime = structuredClone(apiResponse);
  invalidTime.data[0].times.gunes = '25:00';
  assert.throws(() => normalizeImsakiyemSchedule(invalidTime, '100026', '2026-11-03'), /invalid sunrise time/);
  const invalidMinute = structuredClone(apiResponse);
  invalidMinute.data[0].times.gunes = '07:88';
  assert.throws(() => normalizeImsakiyemSchedule(invalidMinute, '100026', '2026-11-03'), /invalid sunrise time/);
});

test('normalizes only valid schedules in the requested Imsakiyem range and keeps metadata', () => {
  const item = (date, copied_from) => ({ date, times: { imsak: '06:03', gunes: '07:28', ogle: '12:52', ikindi: '15:40', aksam: '18:07', yatsi: '19:26' }, meta: { source: 'Diyanet İşleri Başkanlığı', copied_from } });
  const raw = { data: [item('2027-02-08', '9335'), item('2027-02-01', 9334), item('2027-03-01', 99), item('2027-02-01', 123)] };
  const range = normalizeImsakiyemScheduleRange(raw, '100026', '2027-02-01', '2027-02-28');

  assert.deepEqual(range.map(day => day.date), ['2027-02-01', '2027-02-08']);
  assert.equal(range[0].copied_from, 9334);
  assert.equal(range[1].copied_from, '9335');
  assert.equal(range[0].source, 'Diyanet İşleri Başkanlığı');
  assert.throws(() => datesInRange('2027-02-30', '2027-03-01'), /valid YYYY-MM-DD/);
  assert.throws(() => datesInRange('2027-03-02', '2027-03-01'), /must not precede/);
  assert.throws(() => datesInRange('2027-01-01', '2027-02-01'), /cannot exceed 31 days/);
});

test('Imsakiyem client uses the configured location IDs and range endpoint', async () => {
  const requests = [];
  const client = createImsakiyemClient(imsakiyemConfiguration({}), async url => {
    requests.push(url);
    let body;
    if (url.endsWith('/api/locations/countries')) body = [{ id: 2, name: 'Türkiye' }];
    else if (url.includes('/api/locations/states?countryId=2')) body = [{ id: 520, name: 'Bursa' }];
    else if (url.includes('/api/locations/districts?stateId=520')) body = [{ id: 100026, name: 'Osmangazi' }];
    else body = [{ date: '2026-11-03', times: { imsak: '06:03', gunes: '07:28', ogle: '12:52', ikindi: '15:40', aksam: '18:07', yatsi: '19:26' }, meta: { copied_from: 9335 } }];
    return { ok: true, status: 200, json: async () => body };
  });
  assert.equal((await client.countries())[0].id, '2');
  assert.equal((await client.cities()).find(item => item.name === 'Bursa').id, '520');
  assert.equal((await client.districts('520')).find(item => item.name === 'Osmangazi').id, '100026');
  assert.equal((await client.daily('100026', '2026-11-03')).copied_from, 9335);
  assert.ok(requests.some(url => url.endsWith('/api/prayer-times/100026/range?startDate=2026-11-03&endDate=2026-11-03')));
  assert.ok(requests.includes('https://ezanvakti.imsakiyem.com/api/locations/countries'));
  assert.ok(requests.includes('https://ezanvakti.imsakiyem.com/api/locations/states?countryId=2'));
  assert.ok(requests.includes('https://ezanvakti.imsakiyem.com/api/locations/districts?stateId=520'));
});

test('Imsakiyem range client uses the requested dates and normalizes each day', async () => {
  const requests = [];
  const client = createImsakiyemClient(imsakiyemConfiguration({}), async (url, options) => {
    requests.push({ url, options });
    return { ok: true, status: 200, json: async () => ({ success: true, data: [
      { date: '2027-02-01', times: { imsak: '06:10', gunes: '07:40', ogle: '12:55', ikindi: '15:30', aksam: '17:50', yatsi: '19:15' }, meta: { source: 'Diyanet İşleri Başkanlığı', copied_from: '9335' } },
      { date: '2027-02-02', times: { imsak: '06:09', gunes: '07:39', ogle: '12:55', ikindi: '15:31', aksam: '17:51', yatsi: '19:16' }, meta: { source: 'Diyanet İşleri Başkanlığı', copied_from: '9335' } },
    ] }) };
  });

  const range = await client.range('100026', '2027-02-01', '2027-02-02');
  assert.deepEqual(range.map(day => day.date), ['2027-02-01', '2027-02-02']);
  assert.equal(range[0].districtId, '100026');
  assert.equal(range[0].copied_from, '9335');
  assert.equal(range[1].maghrib, '17:51');
  assert.equal(requests[0].options.method, 'GET');
  assert.equal(requests[0].url, 'https://ezanvakti.imsakiyem.com/api/prayer-times/100026/range?startDate=2027-02-01&endDate=2027-02-02');
});

test('Diyanet range client retains the default provider and uses verified dates from its schedule response', async () => {
  const requests = [];
  const client = createDiyanetClient({ baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'u', password: 'p', countryId: '2', timeoutMs: 1000 }, async url => {
    requests.push(url);
    return { ok: true, status: 200, json: async () => url.endsWith('/Auth/Login')
      ? { data: { accessToken: 'test-token' } }
      : [
          { date: '2027-02-01', imsak: '06:10', sunrise: '07:40', dhuhr: '12:55', asr: '15:30', maghrib: '17:50', isha: '19:15' },
          { date: '2027-02-02', imsak: '06:09', sunrise: '07:39', dhuhr: '12:55', asr: '15:31', maghrib: '17:51', isha: '19:16' },
        ] };
  });

  const range = await client.range('100026', '2027-02-01', '2027-02-02');
  assert.deepEqual(range.map(day => day.date), ['2027-02-01', '2027-02-02']);
  assert.equal(range[1].isha, '19:16');
  assert.equal(requests.filter(url => url.endsWith('/api/PrayerTime/Daily/100026')).length, 1);
});

test('Imsakiyem city client normalizes the documented _id response field', async () => {
  const requests = [];
  const client = createImsakiyemClient(imsakiyemConfiguration({}), async (url, options) => {
    requests.push({ url, options });
    return { ok: true, status: 200, json: async () => ({ success: true, data: [{ _id: '520', name: 'Bursa', country_id: '2' }] }) };
  });

  assert.deepEqual(await client.cities(), [{ id: '520', name: 'Bursa', parentId: '2' }]);
  assert.equal(requests[0].url, 'https://ezanvakti.imsakiyem.com/api/locations/states?countryId=2');
  assert.equal(requests[0].options.method, 'GET');
});

test('Imsakiyem cities uses GET with required countryId and reports sanitized upstream failures', async () => {
  const config = imsakiyemConfiguration({});
  const requests = [];
  const api = createImsakiyemClient(config, async (url, options) => {
    requests.push({ url, options });
    return { ok: false, status: 502, json: async () => ({ message: 'sensitive upstream body' }) };
  });
  await assert.rejects(() => api.cities(), error => {
    assert.equal(error.failureStage, 'upstream_http');
    assert.equal(error.upstreamEndpoint, '/api/locations/states');
    assert.equal(error.upstreamStatus, 502);
    assert.equal(error.name, 'UpstreamHttpError');
    return true;
  });
  assert.equal(requests[0].url, 'https://ezanvakti.imsakiyem.com/api/locations/states?countryId=2');
  assert.equal(requests[0].options.method, 'GET');
  assert.equal(requests[0].options.headers.Accept, 'application/json');
});

test('Imsakiyem schema and location normalization failures carry diagnostic stages', async () => {
  const config = imsakiyemConfiguration({});
  const invalidSchema = createImsakiyemClient(config, async () => ({ ok: true, status: 200, json: async () => ({ data: {} }) }));
  await assert.rejects(() => invalidSchema.cities(), error => {
    assert.equal(error.failureStage, 'upstream_schema');
    assert.equal(error.upstreamEndpoint, '/api/locations/states');
    assert.equal(error.upstreamStatus, 200);
    return true;
  });

  const invalidLocation = createImsakiyemClient(config, async () => ({ ok: true, status: 200, json: async () => [{ id: 520 }] }));
  await assert.rejects(() => invalidLocation.cities(), error => {
    assert.equal(error.failureStage, 'location_normalization');
    assert.equal(error.upstreamEndpoint, '/api/locations/states');
    assert.equal(error.upstreamStatus, 200);
    return true;
  });
});

test('proxy exposes sanitized Imsakiyem diagnostics while keeping error details out of the response', async t => {
  const secret = 'upstream payload with private token=do-not-return';
  const client = createImsakiyemClient(imsakiyemConfiguration({}), async () => ({
    ok: true,
    status: 200,
    json: async () => ({ success: true, data: [{ name: secret }] }),
  }));
  const server = createServer({ client, env: { DIYANET_DIAGNOSTICS: '1' } }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const originalError = console.error;
  const logs = [];
  console.error = line => logs.push(String(line));
  try {
    const response = await fetch(`http://127.0.0.1:${server.address().port}/v1/locations/cities`);
    assert.equal(response.status, 502);
    assert.equal(response.headers.get('x-proxy-failure-stage'), 'location_normalization');
    assert.equal(response.headers.get('x-proxy-error-type'), 'Error');
    assert.equal(response.headers.get('x-upstream-endpoint'), '/api/locations/states');
    assert.equal(response.headers.get('x-upstream-status'), '200');
    assert.equal(response.headers.get('x-diyanet-endpoint'), '/api/locations/states');
    const body = await response.text();
    assert.equal(body.includes(secret), false);
    assert.equal(body.includes('do-not-return'), false);
    assert.deepEqual(JSON.parse(body), { error: 'Prayer service is temporarily unavailable', code: 'UPSTREAM_UNAVAILABLE' });
  } finally { console.error = originalError; }
  assert.equal(logs.length, 1);
  assert.equal(logs[0].includes(secret), false);
  assert.equal(logs[0].includes('do-not-return'), false);
  assert.equal(JSON.parse(logs[0]).failureStage, 'location_normalization');
  assert.equal(JSON.parse(logs[0]).endpoint, '/api/locations/states');
});

test('accepts real calendar dates only', () => {
  assert.equal(validDate('2026-11-24'), true);
  assert.equal(validDate('2026-02-30'), false);
  assert.equal(validDate('today'), false);
});

test('normalizes Diyanet ISO and Turkish date formats', () => {
  assert.equal(normalizeDate('2026-11-24T00:00:00'), '2026-11-24');
  assert.equal(normalizeDate('24.11.2026'), '2026-11-24');
});

test('Diyanet client authenticates and unwraps official data envelopes', async () => {
  const requests = [];
  const config = { baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'test-user', password: 'test-password', countryId: 'tr-id', timeoutMs: 1000 };
  const turkishProvinces = Array.from({ length: 81 }, (_, index) => ({
    id: index === 15 ? 520 : 1000 + index,
    name: index === 15 ? 'Bursa' : `İl ${index + 1}`,
    englishName: index === 15 ? 'Bursa' : `Province ${index + 1}`,
    country: { id: 'tr-id', name: 'Türkiye' },
  }));
  const fakeFetch = async (url, options = {}) => {
    requests.push({ url, options });
    let body;
    if (url.endsWith('/Auth/Login')) body = { success: true, data: { accessToken: 'test-token', refreshToken: 'test-refresh' } };
    else if (url.endsWith('/api/v2/Place/Countries')) body = { success: true, data: [{ id: 1, code: 'TR', name: 'Türkiye' }] };
    else if (url.endsWith('/api/v2/Place/States/tr-id')) body = { success: true, data: turkishProvinces };
    else if (url.endsWith('/api/v2/Place/Cities/520')) body = { success: true, data: [{ id: 1612, name: 'Osmangazi', englishName: 'Osmangazi', state: { id: 520 } }] };
    else body = { success: true, data: [validSchedule] };
    return { ok: true, status: 200, json: async () => body };
  };
  const api = createDiyanetClient(config, fakeFetch);
  assert.equal((await api.countries())[0].code, 'TR');
  const cities = await api.cities();
  assert.equal(cities.length, 81);
  assert.equal(cities.find(city => city.name === 'Bursa').id, '520');
  assert.equal((await api.districts('520'))[0].name, 'Osmangazi');
  assert.equal((await api.daily('1612', validSchedule.date)).isha, validSchedule.isha);
  assert.equal(requests.filter(request => request.url.endsWith('/Auth/Login')).length, 1);
  const loginRequest = requests.find(request => request.url.endsWith('/Auth/Login'));
  assert.equal(loginRequest.options.method, 'POST');
  assert.equal(loginRequest.options.headers['Content-Type'], 'application/json');
  assert.deepEqual(JSON.parse(loginRequest.options.body), { email: config.username, password: config.password });
  assert.match(requests[1].options.headers.Authorization, /^Bearer test-token$/);
});

test('does not request country data when login endpoint responds 404', async () => {
  const requests = [];
  const api = createDiyanetClient({
    baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'u', password: 'p', countryId: null, timeoutMs: 1000,
  }, async (url, options = {}) => {
    requests.push({ url, options });
    return { ok: false, status: 404, json: async () => ({ message: 'route not found' }) };
  });

  await assert.rejects(() => api.countries(), error => error.status === 404);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, 'https://awqatsalah.diyanet.gov.tr/Auth/Login');
  assert.equal(requests[0].options.method, 'POST');
});

test('reports Diyanet upstream status and endpoint without exposing error text', async () => {
  const config = { baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'u', password: 'p', countryId: '2', timeoutMs: 1000 };
  const api = createDiyanetClient(config, async url => {
    if (url.endsWith('/Auth/Login')) return { ok: true, status: 200, json: async () => ({ data: { accessToken: 'test-token' } }) };
    return { ok: false, status: 502, json: async () => ({ message: 'secret upstream response must not be logged' }) };
  });
  await assert.rejects(() => api.cities(), error => {
    assert.equal(error.upstreamStatus, 502);
    assert.equal(error.upstreamEndpoint, '/api/v2/Place/States/{countryId}');
    assert.equal(error.failureStage, 'upstream_http');
    assert.equal(error.name, 'UpstreamHttpError');
    return true;
  });
});

test('logs only safe metadata for proxy failures', async t => {
  const secret = 'Bearer do-not-log-this-token';
  const server = createServer({
    client: { cities: async () => { throw Object.assign(new TypeError(secret), { upstreamEndpoint: '/api/v2/Place/States/2', upstreamStatus: 502, failureStage: 'upstream_http' }); } },
    env: { DIYANET_DIAGNOSTICS: '1' },
  }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const originalError = console.error;
  const messages = [];
  console.error = message => messages.push(String(message));
  try {
    const response = await fetch(`http://127.0.0.1:${server.address().port}/v1/locations/cities`);
    assert.equal(response.status, 502);
    assert.equal(response.headers.get('x-diyanet-upstream-status'), '502');
    assert.equal(response.headers.get('x-diyanet-endpoint'), '/api/v2/Place/States/{countryId}');
    assert.equal(response.headers.get('x-proxy-error-type'), 'TypeError');
    assert.equal((await response.json()).code, 'UPSTREAM_UNAVAILABLE');
  } finally { console.error = originalError; }
  assert.equal(messages.length, 1);
  const entry = JSON.parse(messages[0]);
  assert.equal(entry.endpoint, '/api/v2/Place/States/{countryId}');
  assert.equal(entry.upstreamStatus, 502);
  assert.equal(entry.errorType, 'TypeError');
  assert.ok(entry.timestamp);
  assert.equal(messages[0].includes(secret), false);
  assert.equal(messages[0].includes('do-not-log-this-token'), false);
});

test('retries transient GET failures twice but never retries credential POSTs', async () => {
  let getCalls = 0;
  const config = { baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'u', password: 'p', countryId: '1', timeoutMs: 1000 };
  const fakeFetch = async (url, options = {}) => {
    if (url.endsWith('/Auth/Login')) return { ok: true, status: 200, json: async () => ({ data: { accessToken: 't' } }) };
    getCalls++;
    if (getCalls < 3) return { ok: false, status: 503, json: async () => ({}) };
    return { ok: true, status: 200, json: async () => ({ data: [{ id: 1, name: 'Türkiye' }] }) };
  };
  const api = createDiyanetClient(config, fakeFetch);
  assert.equal((await api.countries())[0].name, 'Türkiye');
  assert.equal(getCalls, 3);

  let postCalls = 0;
  const failedLogin = createDiyanetClient({ ...config }, async (_url, options) => {
    postCalls++;
    return { ok: false, status: 503, json: async () => ({}) };
  });
  await assert.rejects(() => failedLogin.countries());
  assert.equal(postCalls, 1);
});

test('proxy validates requests and returns normalized schedule JSON', async t => {
  const provinceList = Array.from({ length: 81 }, (_, index) => ({
    id: index === 15 ? '520' : String(1000 + index), name: index === 15 ? 'Bursa' : `İl ${index + 1}`, parentId: '2',
  }));
  const client = {
    countries: async () => [{ id: '1', name: 'Türkiye', parentId: null }],
    cities: async () => provinceList,
    districts: async cityId => [{ id: '1612', name: 'Osmangazi', parentId: cityId }],
    daily: async (districtId, date) => ({ districtId, ...validSchedule, date }),
  };
  const server = createServer({ client, env: {} }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;

  const countries = await fetch(`${base}/v1/locations/countries`);
  assert.deepEqual(await countries.json(), [{ id: '1', name: 'Türkiye', parentId: null }]);
  const cities = await fetch(`${base}/v1/locations/cities`);
  const cityList = await cities.json();
  assert.equal(cityList.length, 81);
  assert.deepEqual(cityList.find(city => city.name === 'Bursa'), { id: '520', name: 'Bursa', parentId: '2' });
  const districts = await fetch(`${base}/v1/locations/cities/520/districts`);
  assert.deepEqual((await districts.json())[0], { id: '1612', name: 'Osmangazi', parentId: '520' });
  const invalid = await fetch(`${base}/v1/prayer-times/1612/daily?date=2026-02-30`);
  assert.equal(invalid.status, 400);
  const good = await fetch(`${base}/v1/prayer-times/1612/daily?date=2026-11-24`);
  assert.deepEqual(await good.json(), { districtId: '1612', ...validSchedule });
  const missing = await fetch(`${base}/nope`);
  assert.equal(missing.status, 404);
});

test('proxy validates range dates and returns only the client verified range', async t => {
  const client = {
    countries: async () => [], cities: async () => [], districts: async () => [], daily: async () => ({}),
    range: async (districtId, startDate, endDate) => [
      { districtId, date: startDate, ...validSchedule },
      { districtId, date: endDate, ...validSchedule },
    ],
  };
  const server = createServer({ client, env: {} }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;

  const invalid = await fetch(`${base}/v1/prayer-times/100026/range?startDate=2027-02-30&endDate=2027-03-01`);
  assert.equal(invalid.status, 400);
  const tooLong = await fetch(`${base}/v1/prayer-times/100026/range?startDate=2027-01-01&endDate=2027-02-01`);
  assert.equal(tooLong.status, 400);
  const response = await fetch(`${base}/v1/prayer-times/100026/range?startDate=2027-02-01&endDate=2027-02-28`);
  assert.equal(response.status, 200);
  const days = await response.json();
  assert.equal(days.length, 2);
  assert.equal(days[0].districtId, '100026');
});

test('production healthcheck works without a forwarded HTTPS header', async t => {
  const server = createServer({ client: {}, env: { NODE_ENV: 'production' } }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());

  const response = await fetch(`http://127.0.0.1:${server.address().port}/health`);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { status: 'ok' });
  const apiResponse = await fetch(`http://127.0.0.1:${server.address().port}/v1/locations/cities`);
  assert.equal(apiResponse.status, 400);
});

test('graceful shutdown drains the server and logs no sensitive request data', async t => {
  const server = createServer({ client: {}, env: {} }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  const signalSource = new EventEmitter();
  const originalLog = console.log;
  const originalError = console.error;
  const logs = [];
  console.log = message => logs.push(String(message));
  console.error = message => logs.push(String(message));
  try {
    installGracefulShutdown(server, signalSource);
    signalSource.emit('SIGTERM');
    await once(server, 'close');
  } finally {
    console.log = originalLog;
    console.error = originalError;
  }
  assert.ok(logs.some(line => line.includes('"event":"server_shutdown_started","signal":"SIGTERM"')));
  assert.ok(logs.some(line => line.includes('"event":"server_shutdown_complete"')));
  assert.equal(signalSource.exitCode, undefined);
});

test('production entrypoint binds to the PORT environment variable', async t => {
  const portProbe = net.createServer();
  portProbe.listen(0, '127.0.0.1');
  await once(portProbe, 'listening');
  const port = portProbe.address().port;
  await new Promise((resolve, reject) => portProbe.close(error => error ? reject(error) : resolve()));

  const entrypoint = path.join(__dirname, '..', 'src', 'server.js');
  const child = spawn(process.execPath, [entrypoint], {
    env: { ...process.env, NODE_ENV: 'production', PRAYER_PROVIDER: 'imsakiyem', HOST: '0.0.0.0', PORT: String(port) },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  child.stdout.setEncoding('utf8').on('data', chunk => { stdout += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  t.after(async () => {
    if (child.exitCode == null && child.signalCode == null) child.kill('SIGTERM');
    if (child.exitCode == null && child.signalCode == null) await once(child, 'close');
  });

  let response;
  for (let attempt = 0; attempt < 50; attempt++) {
    try {
      response = await fetch(`http://127.0.0.1:${port}/health`);
      break;
    } catch {
      if (child.exitCode != null) break;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
  }
  assert.ok(response, `server did not start; stderr: ${stderr}`);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { status: 'ok' });
  assert.match(stdout, new RegExp(`"event":"server_listening","host":"0\\.0\\.0\\.0","port":${port}`));

  child.kill();
  await once(child, 'close');
});

test('startup configuration errors do not log supplied credentials', async () => {
  const entrypoint = path.join(__dirname, '..', 'src', 'server.js');
  const child = spawn(process.execPath, [entrypoint], {
    env: {
      ...process.env,
      PRAYER_PROVIDER: 'diyanet',
      DIYANET_BASE_URL: 'https://private-user:private-token@[invalid-host',
      DIYANET_USERNAME: 'private-user',
      DIYANET_PASSWORD: 'private-password',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stderr = '';
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  const [exitCode] = await once(child, 'close');
  assert.equal(exitCode, 1);
  assert.deepEqual(JSON.parse(stderr.trim()), { event: 'configuration_error', code: 'INVALID_SERVER_CONFIGURATION' });
  assert.equal(stderr.includes('private-token'), false);
  assert.equal(stderr.includes('private-password'), false);
});

test('live HTTP route preserves all Diyanet provinces and resolves Bursa districts', async t => {
  const provinces = Array.from({ length: 81 }, (_, index) => ({
    id: index === 15 ? 520 : 1000 + index,
    name: index === 15 ? 'Bursa' : `İl ${index + 1}`,
    englishName: index === 15 ? 'Bursa' : `Province ${index + 1}`,
    country: { id: 2, name: 'Türkiye' },
  }));
  const config = { baseUrl: 'https://awqatsalah.diyanet.gov.tr', username: 'test-user', password: 'test-password', countryId: '2', timeoutMs: 1000 };
  const fakeFetch = async url => ({
    ok: true,
    status: 200,
    json: async () => url.endsWith('/Auth/Login')
      ? { data: { accessToken: 'test-token' } }
      : url.endsWith('/api/v2/Place/States/2')
        ? { items: provinces }
        : [{ id: 1612, name: 'Osmangazi', state: { id: 520 } }],
  });
  const client = createDiyanetClient(config, fakeFetch);
  const server = createServer({ client, env: { DIYANET_DIAGNOSTICS: '1' } }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;

  const response = await fetch(`${base}/v1/locations/cities`);
  const cities = await response.json();
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('x-diyanet-states-upstream-count'), '81');
  assert.equal(response.headers.get('x-proxy-states-normalized-count'), '81');
  assert.equal(cities.length, 81);
  assert.equal(cities.find(city => city.name === 'Bursa').id, '520');

  const districtsResponse = await fetch(`${base}/v1/locations/cities/520/districts`);
  const districts = await districtsResponse.json();
  assert.equal(districtsResponse.status, 200);
  assert.equal(districts.find(district => district.name === 'Osmangazi').id, '1612');
});
