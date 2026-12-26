// Guards the query parse that expo-router runs for a deep link. It goes through
// the query-string copy that expo-router loads, and the encoded characters make
// query-string call decode-uri-component. A dependency override that loads that
// package wrongly (0.5.x is ESM-only, so the CommonJS require gets a non-function)
// fails here, instead of at the first real link in the app.
const { test } = require('node:test');
const assert = require('node:assert/strict');

const { getStateFromPath } = require('expo-router/build/react-navigation/core/getStateFromPath');

test('deep-link query parameters are decoded through query-string', () => {
  const config = { screens: { chat: 'chat/:id' } };

  const state = getStateFromPath('/chat/abc?q=a%20b&x=%C3%A9', config);

  assert.deepEqual(state.routes[0].params, { id: 'abc', q: 'a b', x: 'é' });
});
