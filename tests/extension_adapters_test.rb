# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../validation/rack_release'

class ExtensionAdaptersTest < Minitest::Test
  def with_application(source)
    Dir.mktmpdir('chiburu-extension') do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, "require 'openssl'\n#{source}\nChiburu.run(App.new)\n")
      yield entry, File.join(dir, 'build')
    end
  end

  def test_real_openssl_initialization_and_request_digest
    source = <<~'RUBY'
      class App
        VALUE = OpenSSL::Digest::SHA256.hexdigest('abc')
        def call(env)
          [200, {'content-type'=>'text/plain'}, [VALUE, OpenSSL::Digest::SHA256.hexdigest(env['PATH_INFO'])]]
        end
      end
    RUBY
    with_application(source) do |entry, build|
      release = RackRelease.build(entry, build, environment: {'CHIBURU_STATIC_DIAGNOSTICS' => '1'})
      snapshot = JSON.parse(File.read(File.join(build, 'prepared.json'))).fetch('snapshot')
      loader = snapshot.fetch('source_loader')
      assert loader.fetch('events').any? { |e| e['kind']=='require' && e['feature']=='openssl' }
      assert loader.fetch('extensions').any? { |e| e['feature']=='openssl.so' }
      read = loader.fetch('constant_reads').find { |e| e['target']=='OpenSSL::Digest::SHA256' }
      assert_equal 'OpenSSL::Digest', read.fetch('scope')
      record = snapshot.fetch('ireps').fetch(read.fetch('irep'))
      assert record.fetch('instructions').any? { |op| op['op']=='GETMCNST' && op['pc']==read['pc'] }
      compiled = File.join(build,'static','compiled')
      assert_equal 0, JSON.parse(File.read(File.join(compiled,'manifest.json'))).fetch('runtime_dynamic_imports')
      manifest = JSON.parse(File.read(File.join(compiled, 'manifest.json')))
      assert_includes manifest.fetch('function_locals').fetch('retained_functions'), 'sha256_hex'
      check = <<~'JS'
        import {createHash} from 'node:crypto'
        import {readFile} from 'node:fs/promises'
        import assert from 'node:assert/strict'
        import {instantiate} from './app.mjs'
        const app = await instantiate(await readFile('./app.wasm'))
        const sha = s => createHash('sha256').update(s).digest('hex')
        for (const path of ['', 'abc', '沖縄🍓', ...[1,54,55,56,57,63,64,65,119,120,128,4096].map(n=>'a'.repeat(n))]) {
          const reply = await app.call({REQUEST_METHOD:'GET', PATH_INFO:path})
          assert.equal(reply.status, 200)
          assert.equal(new TextDecoder().decode(reply.body), sha('abc') + sha(path))
        }
      JS
      assert system(ENV.fetch('NODE','node'), '--input-type=module', '-e', check, chdir: release)
    end
  end

  def test_redefinition_wins_and_dead_extension_calls_are_not_linked
    source = <<~'RUBY'
      class OpenSSL::Digest::SHA256
        def self.hexdigest(input)
          'overridden'
        end
      end
      class App
        def unused
          OpenSSL::Random.random_bytes(1)
        end
        def call(env)
          [200, {}, [OpenSSL::Digest::SHA256.hexdigest('abc')]]
        end
      end
    RUBY
    with_application(source) do |entry, build|
      release = RackRelease.build(entry, build, environment: {'CHIBURU_STATIC_DIAGNOSTICS' => '1'})
      snapshot = JSON.parse(File.read(File.join(build,'prepared.json'))).fetch('snapshot')
      assert_empty snapshot.fetch('extension_adapters')
      manifest = JSON.parse(File.read(File.join(build, 'static', 'compiled', 'manifest.json')))
      refute_includes manifest.fetch('function_locals').fetch('retained_functions'), 'sha256_hex'
      check = <<~'JS'
        import {readFile} from 'node:fs/promises'
        import assert from 'node:assert/strict'
        import {instantiate} from './app.mjs'
        const app = await instantiate(await readFile('./app.wasm'))
        const reply = await app.call({REQUEST_METHOD:'GET', PATH_INFO:'/'})
        assert.equal(new TextDecoder().decode(reply.body), 'overridden')
      JS
      assert system(ENV.fetch('NODE','node'), '--input-type=module', '-e', check, chdir: release)
    end
  end

  def test_web_crypto_cipher_outside_rack_sessions
    source = <<~'RUBY'
      require 'chiburu/openssl'
      class App
        def call(env)
          cipher = OpenSSL::Cipher.new('AES-128-GCM')
          cipher.encrypt
          cipher.key = '0123456789abcdef'
          iv = cipher.random_iv
          cipher.auth_data = 'metadata'
          body = cipher.update("prefix\x00")
          body << cipher.update(env.fetch('PATH_INFO'))
          body << cipher.final
          [200, {}, [Base64.strict_encode64(iv + cipher.auth_tag + body)]]
        end
      end
    RUBY
    with_application(source) do |entry, build|
      release = RackRelease.build(entry, build)
      check = <<~'JS'
        import {createDecipheriv} from 'node:crypto'
        import {readFile} from 'node:fs/promises'
        import assert from 'node:assert/strict'
        import {instantiate} from './app.mjs'
        const app = await instantiate(await readFile('./app.wasm'))
        await Promise.all(['hello', '沖縄', 'a'.repeat(70000)].map(async path => {
          const reply = await app.call({REQUEST_METHOD:'GET', PATH_INFO:path})
          assert.equal(reply.status, 200)
          const bytes = Buffer.from(new TextDecoder().decode(reply.body), 'base64')
          const cipher = createDecipheriv('aes-128-gcm', '0123456789abcdef', bytes.subarray(0, 12))
          cipher.setAAD(Buffer.from('metadata'))
          cipher.setAuthTag(bytes.subarray(12, 28))
          const result = Buffer.concat([cipher.update(bytes.subarray(28)), cipher.final()])
          assert.equal(result.toString(), 'prefix\x00' + path)
        }))
      JS
      assert system(ENV.fetch('NODE','node'), '--input-type=module', '-e', check, chdir: release)
    end
  end

  def test_native_state_cannot_cross_the_request_boundary
    with_application(<<~'RUBY') do |entry, build|
      class App
        STATE = OpenSSL::Digest::SHA256.new('prefix')
        def call(env)
          [200, {}, [STATE.hexdigest]]
        end
      end
    RUBY
      error = assert_raises(RackRelease::BuildFailed) { RackRelease.build(entry, build) }
      assert_includes error.message, 'native state for OpenSSL::Digest::SHA256'
    end
  end

  def test_reached_unsupported_extension_is_a_compile_error
    with_application(<<~'RUBY') do |entry, build|
      class App
        def call(env)
          [200, {}, [OpenSSL::Random.random_bytes(1)]]
        end
      end
    RUBY
      error = assert_raises(RackRelease::BuildFailed) { RackRelease.build(entry, build) }
      assert_includes error.message, 'OpenSSL::Random#random_bytes'
    end
  end
end
