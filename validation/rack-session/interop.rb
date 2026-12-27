# frozen_string_literal: true

require 'openssl'
require 'json'
require 'base64'
require 'securerandom'
require 'rack/session/encryptor'
require 'open3'

secret = SecureRandom.hex(32)
codec = Rack::Session::Encryptor.new(secret, serialize_json: true, purpose: 'test')
message = {'title' => '沖縄', 'count' => 23, 'state' => [false, nil]}
payload = JSON.generate([secret, codec.encrypt(message), message])
result, status = Open3.capture2(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: payload)
  import assert from 'node:assert/strict';
  import fs from 'node:fs';
  import {createSessionService} from './runtime/host/rack/session.mjs';
  const [secret, cookie, expected] = JSON.parse(fs.readFileSync(0));
  const service = createSessionService(secret);
  const data = await service.open(cookie, 'test');
  assert.deepEqual(JSON.parse(data.ok), expected);
  assert.ok((await createSessionService(null).open(cookie, 'test')).err);
  assert.ok((await createSessionService('short').seal(data.ok, 'test')).err);
  assert.equal((await service.open(cookie, 'other')).ok, '{}');
  const saved = await service.seal(data.ok, 'test');
  assert.notEqual(saved.ok, (await service.seal(data.ok, 'test')).ok);
  assert.ok((await service.seal("x".repeat(3200), 'test')).err);
  process.stdout.write(saved.ok);
JS
raise 'Rack cookie interop failed' unless status.success? && codec.decrypt(result) == message

puts 'Rack::Session::Encryptor V2 JSON cookies matched in both directions'
