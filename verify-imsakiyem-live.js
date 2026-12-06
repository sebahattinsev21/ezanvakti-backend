const assert = require('node:assert/strict');
const { once } = require('node:events');
const { createImsakiyemClient, createServer, imsakiyemConfiguration } = require('../src/server');

async function main() {
  const client = createImsakiyemClient(imsakiyemConfiguration(process.env));
  const server = createServer({ client, env: {} }).listen(0, '127.0.0.1');
  await once(server, 'listening');

  try {
    const base = `http://127.0.0.1:${server.address().port}`;
    const health = await fetch(`${base}/health`);
    assert.equal(health.status, 200);
    assert.deepEqual(await health.json(), { status: 'ok' });

    const citiesResponse = await fetch(`${base}/v1/locations/cities`);
    assert.equal(citiesResponse.status, 200);
    const cities = await citiesResponse.json();
    const bursa = cities.find(item => item.name.toLocaleLowerCase('tr-TR') === 'bursa');
    assert.equal(bursa?.id, '520', 'Bursa must resolve to Imsakiyem state ID 520');

    const districtsResponse = await fetch(`${base}/v1/locations/cities/520/districts`);
    assert.equal(districtsResponse.status, 200);
    const districts = await districtsResponse.json();
    const osmangazi = districts.find(item => item.name.toLocaleLowerCase('tr-TR') === 'osmangazi');
    assert.equal(osmangazi?.id, '100026', 'Osmangazi must resolve to Imsakiyem district ID 100026');

    const date = process.env.VERIFY_DATE || new Date().toISOString().slice(0, 10);
    const scheduleResponse = await fetch(`${base}/v1/prayer-times/100026/daily?date=${encodeURIComponent(date)}`);
    assert.equal(scheduleResponse.status, 200);
    const schedule = await scheduleResponse.json();
    assert.equal(schedule.date, date);
    for (const field of ['imsak', 'sunrise', 'dhuhr', 'asr', 'maghrib', 'isha']) {
      assert.match(schedule[field], /^\d{2}:\d{2}$/, `Expected a valid ${field} time`);
    }
    assert.equal(typeof schedule.source, 'string');
    assert.ok(schedule.copied_from != null, 'Expected copied_from metadata for Osmangazi');

    console.log(JSON.stringify({
      health: health.status,
      cities: cities.length,
      bursa: bursa.id,
      osmangazi: osmangazi.id,
      scheduleDate: schedule.date,
      timeFields: 6,
      source: schedule.source,
      copied_from: schedule.copied_from,
    }));
  } finally {
    await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  }
}

main().catch(error => {
  console.error(`Live Imsakiyem verification failed: ${error.message}`);
  process.exitCode = 1;
});
