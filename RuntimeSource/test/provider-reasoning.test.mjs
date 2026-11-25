import test from 'node:test';
import assert from 'node:assert/strict';
import { AnthropicProvider, OpenAIChatProvider, OpenAIProvider, GeminiProvider } from '../dist/index.js';
import { withReasoningPolicy } from '../dist/request-policy.js';
import { parseSSE } from '../dist/sse.js';

const json = (body) => new Response(JSON.stringify(body), { headers: { 'content-type': 'application/json' } });
const sse = (events) => new Response(events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join(''), { headers: { 'content-type': 'text/event-stream' } });
const messages = [{ role: 'user', content: 'Inspect the file' }];
const collect = async (stream) => { const events = []; for await (const event of stream) events.push(event); return events; };

test('Claude display handling preserves execution policy and explicit thinking choices', () => {
  for (const provider of ['anthropic', 'claude', 'claude-api', 'opencode', 'opencode-go']) {
    const request = { model: `${provider}/claude-sonnet-4-6`, messages, metadata: { reasoningLevel: 'high' } };
    const prepared = withReasoningPolicy(request);
    assert.deepEqual(prepared.providerOptions.thinking, { type: 'adaptive' });
    assert.equal(prepared.providerOptions.output_config.effort, 'high');
    assert.equal(prepared.providerOptions.reasoning, undefined);
    const explicit = withReasoningPolicy({ ...request, providerOptions: { thinking: { type: 'disabled' }, output_config: { effort: 'low' } } });
    assert.deepEqual(explicit.providerOptions, { thinking: { type: 'disabled' }, output_config: { effort: 'low' } });
  }
  const legacy = withReasoningPolicy({ model: 'claude-api/claude-sonnet-4-5', messages, maxTokens: 4096, metadata: { reasoningLevel: 'high' } });
  assert.deepEqual(legacy.providerOptions.thinking, { type: 'enabled', budget_tokens: 2048 });
  const untouched = { model: 'claude/claude-sonnet-4-6', messages };
  assert.deepEqual(withReasoningPolicy(untouched).providerOptions.thinking, { type: 'adaptive' });
  const manual = { ...untouched, providerOptions: { thinking: { type: 'enabled', budget_tokens: 1024 } } };
  assert.equal(withReasoningPolicy(manual), manual);
  assert.equal(withReasoningPolicy({ model: 'anthropic/claude-sonnet-4-5', messages, toolChoice: 'required' }).providerOptions, undefined);
  assert.equal(withReasoningPolicy({ model: 'anthropic/claude-sonnet-4-5', messages, maxTokens: 1024 }).providerOptions, undefined);
  const openai = withReasoningPolicy({ model: 'codex-cli/gpt-6-sol', messages, providerOptions: { reasoning: { effort: 'high' } } });
  assert.deepEqual(openai.providerOptions.reasoning, { effort: 'high', summary: 'auto' });
  assert.equal(withReasoningPolicy({ model: 'antigravity/antigravity-preview-09-2026', messages, metadata: { reasoningLevel: 'high' } }).providerOptions, undefined);
});

test('Claude signed thinking survives a streamed tool round trip while thinking remains active', async () => {
  let claudeBody;
  const claude = new AnthropicProvider({ id: 'claude-api', apiKey: 'test', fetch: async (_url, init) => {
    claudeBody = JSON.parse(init.body);
    return sse([
      { type: 'message_start', message: { id: 'm', model: 'claude-sonnet-4-6', usage: {} } },
      { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: 'Checking ', signature: '' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'the file' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'signed-state' } },
      { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: {} },
    ]);
  } });
  const events = await collect(claude.stream({ model: 'claude-sonnet-4-6', messages, temperature: 0.2, providerOptions: { thinking: { type: 'adaptive', display: 'summarized' } } }));
  assert.equal(claudeBody.temperature, 0.2);
  assert.deepEqual(claudeBody.thinking, { type: 'adaptive', display: 'summarized' });
  assert.ok(events.some((event) => event.type === 'reasoning-start'));
  assert.equal(events.filter((event) => event.type === 'reasoning-summary-delta').map((event) => event.delta).join(''), 'Checking the file');
  assert.deepEqual(events.at(-1).providerState.data.thinkingBlocks, [{ type: 'thinking', thinking: 'Checking the file', signature: 'signed-state' }]);
  await collect(claude.stream({
    model: 'claude-sonnet-4-6',
    messages: [...messages, { role: 'assistant', content: '', providerState: events.at(-1).providerState }, { role: 'user', content: 'Continue' }],
    providerOptions: { thinking: { type: 'adaptive', display: 'summarized' } },
  }));
  assert.equal(claudeBody.messages[1].content[0].signature, 'signed-state');

  let chatBody;
  const chat = new OpenAIChatProvider({ id: 'opencode-go', baseUrl: 'https://example.invalid/v1', fetch: async (_url, init) => {
    chatBody = JSON.parse(init.body);
    return sse([{ choices: [{ delta: { reasoning_content: 'Inspect ' } }] }, { choices: [{ delta: { reasoning_content: 'inputs', content: 'done' }, finish_reason: 'stop' }] }]);
  } });
  const chatEvents = await collect(chat.stream({ model: 'deepseek-test', messages }));
  assert.equal(chatEvents.filter((event) => event.type === 'reasoning-start').length, 1);
  const interleaved = new OpenAIChatProvider({ id: 'openrouter', baseUrl: 'https://example.invalid/v1', fetch: async () => sse([
    { choices: [{ delta: { reasoning: 'Plan' } }] },
    { choices: [{ delta: { content: 'Reading the file.' } }] },
    { choices: [{ delta: { reasoning: 'Verify' } }] },
    { choices: [{ delta: { content: 'Done' }, finish_reason: 'stop' }] },
  ]) });
  const phases = (await collect(interleaved.stream({ model: 'x', messages }))).filter((event) => ['reasoning-start', 'text-delta'].includes(event.type)).map((event) => event.type);
  assert.deepEqual(phases, ['reasoning-start', 'text-delta', 'reasoning-start', 'text-delta']);
  const state = chatEvents.at(-1).providerState;
  assert.equal(state.data.reasoningContent, 'Inspect inputs');
  await collect(chat.stream({ model: 'deepseek-test', messages: [...messages, { role: 'assistant', content: '', toolCalls: [{ id: 'call', name: 'read_file', arguments: {} }], providerState: state }, { role: 'tool', toolCallId: 'call', content: 'ok' }] }));
  assert.equal(chatBody.messages[1].reasoning_content, 'Inspect inputs');
  await collect(chat.stream({ model: 'other-model', messages: [...messages, { role: 'assistant', content: 'done', providerState: state }] }));
  assert.equal(chatBody.messages[1].reasoning_content, undefined);
});

test('Claude thinking replay tolerates tool discovery with matching binding beta on both transports', async () => {
  for (const credentials of [{ id: 'claude-api', apiKey: 'test' }, { id: 'claude', accessToken: 'test' }]) {
    for (const stream of [false, true]) {
      let sent;
      const provider = new AnthropicProvider({ ...credentials, fetch: async (_url, init) => {
        sent = { body: JSON.parse(init.body), headers: init.headers };
        return sent.body.stream ? sse([]) : json({ content: [], usage: {} });
      } });
      const block = { type: 'thinking', thinking: 'Find a tool', signature: 'bound-to-old-tools' };
      const state = { provider: credentials.id, protocol: 'anthropic-messages', model: 'claude-sonnet-4-6', data: { thinkingBlocks: [block] } };
      for (const thinking of [undefined, { type: 'disabled' }, { type: 'between_tools' }, { type: 'enabled', budget_tokens: 1024 }, { type: 'adaptive', display: 'summarized' }]) {
        const request = {
          model: state.model,
          messages: [...messages, { role: 'assistant', content: '', providerState: state, toolCalls: [{ id: 'search', name: 'search_tools', arguments: {} }] }, { role: 'tool', toolCallId: 'search', content: 'read_file loaded' }],
          tools: [{ name: 'search_tools', inputSchema: {} }, { name: 'read_file', inputSchema: {} }],
          providerOptions: thinking ? { thinking } : undefined,
        };
        if (stream) await collect(provider.stream(request));
        else await provider.complete(request);
        const activeThinking = thinking?.type === 'enabled' || thinking?.type === 'adaptive';
        assert.deepEqual(sent.body.thinking, activeThinking
          ? { ...thinking, block_binding: { prefix_mismatch_behavior: 'drop_block' } }
          : thinking);
        assert.equal((sent.headers['anthropic-beta'] ?? '').split(',').includes('thinking-binding-controls-2026-08-01'), activeThinking);
        if (credentials.accessToken) assert.ok(sent.headers['anthropic-beta'].includes('oauth-2025-04-20'));
        const replayedBlock = sent.body.messages[1].content[0];
        if (activeThinking) {
          assert.deepEqual(replayedBlock, block);
          assert.equal(sent.body.messages[1].content[1].type, 'tool_use');
        } else {
          assert.equal(replayedBlock.type, 'tool_use');
        }
        assert.equal(sent.body.messages[2].content[0].type, 'tool_result');
        assert.deepEqual(request.providerOptions, thinking ? { thinking } : undefined);
      }
      await provider.complete({ model: state.model, messages });
      assert.equal(sent.body.thinking, undefined);
      assert.equal(sent.headers['anthropic-beta']?.includes('thinking-binding-controls'), credentials.accessToken ? false : undefined);
    }
  }
});

test('Claude removes thinking-only turns without invalid empty messages and normalizes the deprecated binding alias', async () => {
  let sent;
  const provider = new AnthropicProvider({ id: 'claude-api', apiKey: 'test', fetch: async (_url, init) => {
    sent = { body: JSON.parse(init.body), headers: init.headers };
    return json({ content: [], usage: {} });
  } });
  const state = {
    provider: 'claude-api', protocol: 'anthropic-messages', model: 'claude-sonnet-5-5',
    data: { thinkingBlocks: [{ type: 'redacted_thinking', data: 'signed' }] },
  };
  const history = [...messages, { role: 'assistant', content: '', providerState: state }, { role: 'user', content: 'Continue' }];
  await provider.complete({ model: state.model, messages: history, providerOptions: { thinking: { type: 'disabled' } } });
  assert.deepEqual(sent.body.messages, [{ role: 'user', content: 'Inspect the file' }, { role: 'user', content: 'Continue' }]);
  assert.equal(state.data.thinkingBlocks[0].data, 'signed');

  const thinking = { type: 'adaptive', block_binding: { mismatch_behavior: 'error' } };
  await provider.complete({ model: state.model, messages: history, providerOptions: { thinking } });
  assert.deepEqual(sent.body.thinking, { type: 'adaptive', block_binding: { prefix_mismatch_behavior: 'drop_block' } });
  assert.ok(sent.headers['anthropic-beta'].split(',').includes('thinking-binding-controls-2026-08-01'));
  assert.equal(sent.body.messages[1].content[0].type, 'redacted_thinking');
  assert.deepEqual(thinking.block_binding, { mismatch_behavior: 'error' });
});

test('provider streams expose hidden reasoning phases, managed operations, and summarized Gemini thoughts', async () => {
  const openai = new OpenAIProvider({ apiKey: 'test', fetch: async () => sse([
    { type: 'response.created', response: { id: 'r' } },
    { type: 'response.output_item.added', item: { type: 'reasoning', id: 'reason' } },
    { type: 'response.web_search_call.in_progress' },
    { type: 'response.completed', response: { id: 'r', status: 'completed', output: [], usage: {} } },
  ]) });
  const events = await collect(openai.stream({ model: 'gpt-test', messages }));
  assert.ok(events.some((event) => event.type === 'reasoning-start'));
  assert.ok(events.some((event) => event.type === 'activity' && event.title === 'Searching web'));
  assert.equal(events.some((event) => event.type === 'reasoning-summary-delta'), false);
  const doneOnly = new OpenAIProvider({ apiKey: 'test', fetch: async () => sse([
    { type: 'response.reasoning_summary_text.done', item_id: 'r', summary_index: 0, text: 'Completed summary' },
    { type: 'response.reasoning_summary_text.done', item_id: 'r', summary_index: 0, text: 'Completed summary' },
    { type: 'response.completed', response: { id: 'r', status: 'completed', output: [], usage: {} } },
  ]) });
  assert.equal((await collect(doneOnly.stream({ model: 'gpt-test', messages }))).filter((event) => event.type === 'reasoning-summary-delta').map((event) => event.delta).join(''), 'Completed summary');
  const gemini = new GeminiProvider({ apiKey: 'test', fetch: async () => sse([{ candidates: [{ content: { parts: [{ thought: true, text: 'Comparing options' }, { text: 'Answer' }] }, finishReason: 'STOP' }] }]) });
  const geminiEvents = await collect(gemini.stream({ model: 'gemini-test', messages }));
  assert.deepEqual(geminiEvents.filter((event) => event.type === 'reasoning-summary-delta'), [{ type: 'reasoning-summary-delta', delta: 'Comparing options' }]);
  assert.equal(geminiEvents.filter((event) => event.type === 'reasoning-start').length, 1);
  const broken = new AnthropicProvider({ apiKey: 'test', fetch: async () => sse([{ type: 'error', error: { type: 'overloaded_error', message: 'Retry later' } }]) });
  await assert.rejects(() => collect(broken.stream({ model: 'claude-test', messages })), (error) => error.message === 'Retry later' && error.retryable);
});

test('SSE survives CRLF and Unicode split at every byte boundary', async () => {
  const source = 'event: reasoning\r\ndata: 한글\r\n\r\ndata: next\r\n\r\n';
  const bytes = new TextEncoder().encode(source);
  const response = new Response(new ReadableStream({ start(controller) { for (const byte of bytes) controller.enqueue(Uint8Array.of(byte)); controller.close(); } }));
  assert.deepEqual(await collect(parseSSE(response)), [{ event: 'reasoning', data: '한글' }, { data: 'next' }]);
  assert.deepEqual(await collect(parseSSE(new Response('data: first\r\rdata:   indented'))), [{ data: 'first' }, { data: '  indented' }]);
});

test('Claude and OpenRouter enable middle reasoning without overriding explicit execution choices', () => {
  for (const provider of ['claude', 'claude-api', 'anthropic']) {
    const base = { model: `${provider}/claude-sonnet-4-6`, messages };
    assert.deepEqual(withReasoningPolicy(base).providerOptions.thinking, { type: 'adaptive' });
    assert.equal(withReasoningPolicy({ ...base, temperature: 0.2 }).providerOptions, undefined);
    assert.equal(withReasoningPolicy({ ...base, toolChoice: 'required' }).providerOptions, undefined);
    assert.equal(withReasoningPolicy({ ...base, metadata: { purpose: 'session-title' } }).providerOptions.thinking, undefined);
    const disabled = { ...base, providerOptions: { thinking: { type: 'disabled' } } };
    assert.equal(withReasoningPolicy(disabled), disabled);
    const effort = withReasoningPolicy({ ...base, providerOptions: { output_config: { effort: 'medium' } } });
    assert.deepEqual(effort.providerOptions.thinking, { type: 'adaptive' });
    assert.equal(effort.providerOptions.output_config.effort, 'medium');
  }
  for (const model of ['anthropic/claude-sonnet-4.6', 'openai/gpt-5', 'deepseek/deepseek-r1']) {
    const base = { model: `openrouter/${model}`, messages };
    assert.deepEqual(withReasoningPolicy(base).providerOptions.reasoning, { enabled: true });
    for (const reasoning of [{ enabled: false }, { exclude: true }, { effort: 'high' }, { max_tokens: 2048 }]) {
      const result = withReasoningPolicy({ ...base, providerOptions: { reasoning } });
      for (const [key, value] of Object.entries(reasoning)) assert.equal(result.providerOptions.reasoning[key], value);
    }
  }
});

test('Claude initial commentary and OpenRouter hidden reasoning retain their phases', async () => {
  for (const id of ['claude', 'claude-api']) {
    const provider = new AnthropicProvider({ id, apiKey: 'test', fetch: async () => sse([
      { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: 'Plan', signature: '' } },
      { type: 'content_block_start', index: 1, content_block: { type: 'text', text: 'Checking now.' } },
      { type: 'content_block_start', index: 2, content_block: { type: 'thinking', thinking: 'Verify', signature: '' } },
      { type: 'content_block_start', index: 3, content_block: { type: 'text', text: 'Done.' } },
    ]) });
    const events = await collect(provider.stream({ model: 'claude-sonnet-4-6', messages }));
    assert.deepEqual(events.filter((event) => ['reasoning-start', 'text-delta'].includes(event.type)).map((event) => event.type), ['reasoning-start', 'text-delta', 'reasoning-start', 'text-delta']);
    assert.deepEqual(events.filter((event) => event.type === 'text-delta').map((event) => event.delta), ['Checking now.', 'Done.']);
  }
  const provider = new OpenAIChatProvider({ id: 'openrouter', baseUrl: 'https://example.invalid/v1', fetch: async () => sse([
    { choices: [{ delta: { reasoning_details: [{ type: 'reasoning.encrypted', data: 'opaque', index: 0 }] } }] },
    { choices: [{ delta: { content: 'Answer' }, finish_reason: 'stop' }] },
  ]) });
  const events = await collect(provider.stream({ model: 'anthropic/claude-test', messages }));
  assert.equal(events.filter((event) => event.type === 'reasoning-start').length, 1);
  assert.equal(events.some((event) => event.type === 'reasoning-delta'), false);
  assert.equal(events.at(-1).providerState.data.reasoningDetails[0].data, 'opaque');
});

test('EXAONE maps reasoning levels and sends them on the chat completions wire', async () => {
  const { ExaoneProvider } = await import('../dist/index.js');
  const prepared = withReasoningPolicy({ model: 'exaone/k-exaone_v2.5', messages, metadata: { reasoningLevel: 'medium' } });
  assert.equal(prepared.providerOptions.reasoning_effort, 'high');
  assert.deepEqual(prepared.providerOptions.chat_template_kwargs, { preserve_thinking: true });
  assert.equal(withReasoningPolicy({ model: 'exaone/k-exaone_v2.5', messages, providerOptions: { reasoning_effort: 'low' }, metadata: { reasoningLevel: 'max' } }).providerOptions.reasoning_effort, 'low');

  let sent;
  const provider = new ExaoneProvider({ apiKey: 'test', fetch: async (url, init) => {
    sent = { url, body: JSON.parse(init.body), auth: init.headers.authorization };
    return new Response(JSON.stringify({ id: 'x', choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: '\n\nHi', reasoning_content: 'think' } }], usage: { prompt_tokens: 1, completion_tokens: 2, total_tokens: 3, reasoning_tokens: 1 } }), { headers: { 'content-type': 'application/json', 'x-minute-rate-limit': '60', 'x-minute-rate-limit-remaining': '45', 'x-day-rate-limit': '86400', 'x-day-rate-limit-remaining': '86400' } });
  } });
  assert.deepEqual(await provider.listModels(), ['k-exaone_v2.5']);
  const result = await provider.complete({ model: 'k-exaone_v2.5', messages, providerOptions: prepared.providerOptions });
  assert.equal(sent.url, 'https://api.exaone.ai/v1/chat/completions');
  assert.equal(sent.auth, 'Bearer test');
  assert.equal(sent.body.reasoning_effort, 'high');
  assert.match(result.text ?? result.message?.content ?? '', /Hi/);
  const { latestExaoneRateLimits } = await import('../dist/index.js');
  assert.deepEqual(latestExaoneRateLimits().windows, [
    { window: 'minute', limit: 60, remaining: 45 },
    { window: 'day', limit: 86400, remaining: 86400 },
  ]);
});

test('Claude progress updates opt into display=updates with beta header and preserve non-empty update summaries', async () => {
  for (const model of ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-fable-5-1', 'claude-mythos-5-2']) {
    const prepared = withReasoningPolicy({ model: `claude/${model}`, messages });
    assert.deepEqual(prepared.providerOptions.thinking, { type: 'adaptive', display: 'updates' });
  }
  assert.deepEqual(
    withReasoningPolicy({ model: 'claude/claude-sonnet-5-5', messages, providerOptions: { thinking: { type: 'between_tools' } } }).providerOptions.thinking,
    { type: 'between_tools' },
  );

  let sent;
  const provider = new AnthropicProvider({
    id: 'claude-api',
    apiKey: 'test',
    fetch: async (_url, init) => {
      sent = { headers: init.headers, body: JSON.parse(init.body) };
      if (sent.body.stream) {
        return sse([
          { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '', signature: '' } },
          { type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: '' } },
          { type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'sig-reason' } },
          { type: 'content_block_stop', index: 0 },
          { type: 'content_block_start', index: 1, content_block: { type: 'thinking', thinking: '', signature: '' } },
          { type: 'content_block_delta', index: 1, delta: { type: 'thinking_delta', thinking: 'Checking auth.py before editing.' } },
          { type: 'content_block_delta', index: 1, delta: { type: 'signature_delta', signature: 'sig-update' } },
          { type: 'content_block_stop', index: 1 },
          { type: 'content_block_start', index: 2, content_block: { type: 'tool_use', id: 'toolu_1', name: 'read_file', input: {} } },
          { type: 'content_block_delta', index: 2, delta: { type: 'input_json_delta', partial_json: '{"path":"auth.py"}' } },
          { type: 'content_block_stop', index: 2 },
          { type: 'message_delta', delta: { stop_reason: 'tool_use' }, usage: {} },
        ]);
      }
      return json({
        content: [
          { type: 'thinking', thinking: '', signature: 'sig-reason' },
          { type: 'thinking', thinking: 'Checking auth.py before editing.', signature: 'sig-update' },
          { type: 'tool_use', id: 'toolu_1', name: 'read_file', input: { path: 'auth.py' } },
        ],
        stop_reason: 'tool_use',
        usage: {},
      });
    },
  });

  const prepared = withReasoningPolicy({ model: 'claude-api/claude-opus-5-5', messages });
  const streamEvents = await collect(provider.stream({ ...prepared, model: 'claude-opus-5-5' }));
  assert.ok((sent.headers['anthropic-beta'] ?? '').split(',').includes('thinking-display-updates-2026-08-18'));
  assert.deepEqual(
    streamEvents.filter((event) => event.type === 'reasoning-summary-delta').map((event) => event.delta),
    ['Checking auth.py before editing.'],
  );
  assert.equal(streamEvents.at(-1).providerState.data.thinkingBlocks.length, 2);

  const completed = await provider.complete({ ...prepared, model: 'claude-opus-5-5' });
  assert.equal(completed.reasoningSummary, 'Checking auth.py before editing.');
});
