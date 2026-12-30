const assert = require('node:assert/strict');
const { quote, remaining, EARLY_BIRD_END: end } = require('../team-registration.js');
assert.equal(quote(4, 4, 0, end - 1).total, 2700);
assert.equal(quote(4, 4, 0, end).total, 2900);
assert.equal(quote(6, 2, 3, end - 1).total, 2925);
assert.equal(quote(4, 0, 0, end - 1).total, 2300);
assert.equal(remaining(end).expired, true);
assert.equal(remaining(end - 1000).seconds, 1);
assert.deepEqual(remaining(end + 1000), { days: 0, hours: 0, minutes: 0, seconds: 0, expired: true });
for (const args of [[3, 3, 0], [4, 5, 0], [4, 0, -1], [4.5, 0, 0], [NaN, 0, 0]]) {
  assert.throws(() => quote(...args));
}
assert.equal(new Date(end).toISOString(), '2027-06-01T07:00:00.000Z');
console.log('BEB registration pricing and countdown checks passed.');
