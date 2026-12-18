# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'
require 'json'
require 'net/http'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

# If the top-level guard is ever lost, requiring main.rb runs the step and its
# `exit` would end this suite before a single test runs. Fail loudly instead.
begin
  require MAIN_RB
rescue SystemExit => e
  abort "main.rb ran its step on require (exit #{e.status}); top-level code must stay inside `if __FILE__ == $PROGRAM_NAME`."
end

# main.rb colours its output with the `colored` gem, which the step's runtime
# provides. Without it (bare test environment) add no-op fallbacks so the
# functions under test can still call `.red`, `.green` and `.yellow`.
%i[red green yellow].each do |color|
  String.define_method(color) { self } unless String.method_defined?(color)
end

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

# Build a Net::HTTP response object without touching the network.
def http_response(klass, code, message, body = '')
  res = klass.new('1.1', code, message)
  res.instance_variable_set(:@read, true)
  res.instance_variable_set(:@body, body)
  res
end

def ok_response(body)
  http_response(Net::HTTPOK, '200', 'OK', body)
end

def error_response(body = 'boom')
  http_response(Net::HTTPInternalServerError, '500', 'Internal Server Error', body)
end

# Stub Net::HTTP.start so no real connection is opened. Records every request
# (and the start arguments) and answers with the given responses in order.
def stub_http(*responses)
  calls = []
  queue = responses.dup
  last  = responses.last
  allow(Net::HTTP).to receive(:start) do |host, port, opts, &blk|
    http = Object.new
    http.define_singleton_method(:request) do |req|
      calls << { host: host, port: port, opts: opts, req: req }
      queue.empty? ? last : queue.shift
    end
    blk.call(http)
  end
  calls
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe 'loading main.rb' do
  it 'defines the step functions without running the step' do
    %i[env_has_key run_command abort_with0 upload post build test_results
       check_status check_status_for_all_builds].each do |fn|
      expect(Object.private_method_defined?(fn) || Object.method_defined?(fn)).to be(true), fn.to_s
    end
    expect(defined?($build_result)).to be_nil
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#env_has_key' do
  around do |example|
    old = ENV['_LT_TEST_VAR']
    example.run
  ensure
    ENV['_LT_TEST_VAR'] = old
  end

  before { allow($stdout).to receive(:puts) }

  it 'returns the value when the key is set' do
    ENV['_LT_TEST_VAR'] = 'hello'
    expect(env_has_key('_LT_TEST_VAR')).to eq('hello')
  end

  it 'aborts when the key is missing' do
    ENV.delete('_LT_TEST_VAR')
    expect { env_has_key('_LT_TEST_VAR') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Missing _LT_TEST_VAR.'))
  end

  it 'aborts when the value is an empty string' do
    ENV['_LT_TEST_VAR'] = ''
    expect { env_has_key('_LT_TEST_VAR') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Missing _LT_TEST_VAR.'))
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  before { allow($stdout).to receive(:puts) }

  it 'passes the composed command string to system and returns on success' do
    allow(self).to receive(:system).and_return(true)
    expect { run_command('echo "a b"') }.not_to raise_error
    expect(self).to have_received(:system).with('echo "a b"')
  end

  it 'aborts with the exit code when the command fails' do
    allow(self).to receive(:system) do
      Process.wait(Process.spawn(RbConfig.ruby, '-e', 'exit 3'))
      false
    end
    expect { run_command('failing-command') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Unexpected exit with code 3'))
  end

  it 'aborts when the command is empty and system cannot run it' do
    allow(self).to receive(:system).and_return(nil)
    expect { run_command('') }.to raise_error(SystemExit)
    expect(self).to have_received(:system).with('')
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#abort_with0' do
  before { allow($stdout).to receive(:puts) }

  it 'prints an @@[error] line and exits with status 0' do
    expect { abort_with0('Something broke') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(0) }
    expect($stdout).to have_received(:puts).with(include('@@[error] Something broke'))
  end

  it 'still exits when the message is nil' do
    expect { abort_with0(nil) }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('@@[error] '))
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#upload' do
  let(:tmpdir) { Dir.mktmpdir('lt_upload_test') }
  let(:apk)    { File.join(tmpdir, 'app.apk').tap { |p| File.write(p, 'apk-bytes') } }

  before { allow($stdout).to receive(:puts) }
  after  { FileUtils.rm_rf(tmpdir) }

  it 'posts the file as multipart form data with basic auth and returns parsed JSON' do
    calls = stub_http(ok_response('{"app_id":"lt://APP123"}'))
    result = upload(apk, APK_UPLOAD_ENDPOINT, 'user', 'key')

    expect(result).to eq(app_id: 'lt://APP123')
    call = calls.first
    expect(call[:host]).to eq('manual-api.lambdatest.com')
    expect(call[:opts]).to eq(use_ssl: true)
    expect(call[:req]).to be_a(Net::HTTP::Post)
    expect(call[:req].path).to eq('/app/uploadFramework')
    expect(call[:req]['authorization']).to eq("Basic #{['user:key'].pack('m0')}")
  end

  it 'aborts when the server answers with an error' do
    stub_http(error_response('quota exceeded'))
    expect { upload(apk, APK_UPLOAD_ENDPOINT, 'user', 'key') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include("Failed to upload file #{apk}").and(include('HTTP 500')))
  end

  it 'raises before any request when the file does not exist' do
    allow(Net::HTTP).to receive(:start)
    expect { upload(File.join(tmpdir, 'missing.apk'), APK_UPLOAD_ENDPOINT, 'u', 'k') }.to raise_error(Errno::ENOENT)
    expect(Net::HTTP).not_to have_received(:start)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#post' do
  before { allow($stdout).to receive(:puts) }

  it 'sends the JSON payload with basic auth to the mobile API and returns parsed JSON' do
    calls = stub_http(ok_response('{"status":["Success"]}'))
    result = post('{"a":1}', APP_AUTOMATE_BUILD_ENDPOINT, 'user', 'key')

    expect(result).to eq(status: ['Success'])
    req = calls.first[:req]
    expect(calls.first[:host]).to eq('mobile-api.lambdatest.com')
    expect(req.path).to eq('/framework/v1/espresso/build')
    expect(req.body).to eq('{"a":1}')
    expect(req['content-type']).to eq('application/json')
    expect(req['authorization']).to eq("Basic #{['user:key'].pack('m0')}")
  end

  it 'sends an empty body when the payload is empty' do
    calls = stub_http(ok_response('{}'))
    expect(post('', APP_AUTOMATE_BUILD_ENDPOINT, 'user', 'key')).to eq({})
    expect(calls.first[:req].body).to eq('')
  end

  it 'aborts when the server answers with an error' do
    stub_http(error_response('bad payload'))
    expect { post('{}', APP_AUTOMATE_BUILD_ENDPOINT, 'user', 'key') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include("POST request to #{APP_AUTOMATE_BUILD_ENDPOINT} failed").and(include('bad payload')))
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#build' do
  before { allow($stdout).to receive(:puts) }

  it 'injects app and testSuite into the payload and returns the successful build ids' do
    captured = nil
    allow(self).to receive(:post) do |json, endpoint, _u, _k|
      captured = [JSON.parse(json), endpoint]
      { status: %w[Success Failed], buildId: ['B1', ''], message: ['ok', 'no device'] }
    end

    successful, result = build({ 'device' => ['Pixel'] }, 'lt://APP', 'lt://TEST', 'u', 'k')

    expect(captured).to eq([{ 'device' => ['Pixel'], 'app' => 'lt://APP', 'testSuite' => 'lt://TEST' },
                            APP_AUTOMATE_BUILD_ENDPOINT])
    expect(successful).to eq(['B1'])
    expect(result[:buildId]).to eq(['B1', ''])
    expect($stdout).to have_received(:puts).with(include('Build 2 failed: no device'))
  end

  it 'aborts when every build fails' do
    allow(self).to receive(:post).and_return(status: ['Failed'], buildId: [''], message: ['nope'])
    expect { build({}, 'a', 't', 'u', 'k') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('All builds failed. Exiting.'))
  end

  it 'aborts when the build list is empty' do
    allow(self).to receive(:post).and_return(status: [], buildId: [], message: [])
    expect { build({}, 'a', 't', 'u', 'k') }.to raise_error(SystemExit)
  end

  it 'raises with context when the response has no status list' do
    allow(self).to receive(:post).and_return(error: 'unauthorized')
    expect { build({}, 'a', 't', 'u', 'k') }.to raise_error(RuntimeError, /missing 'status' list/)
  end

  it 'raises with context when the response has no buildId list' do
    allow(self).to receive(:post).and_return(status: ['Success'])
    expect { build({}, 'a', 't', 'u', 'k') }.to raise_error(RuntimeError, /missing 'buildId' or 'message' list/)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#test_results' do
  let(:tmpdir)   { Dir.mktmpdir('lt_results_test') }
  let(:env_file) { File.join(tmpdir, 'ac_env') }

  around do |example|
    old = ENV.to_h.slice('AC_OUTPUT_DIR', 'AC_ENV_FILE_PATH')
    example.run
  ensure
    %w[AC_OUTPUT_DIR AC_ENV_FILE_PATH].each { |k| ENV[k] = old[k] }
  end

  before do
    allow($stdout).to receive(:puts)
    ENV['AC_OUTPUT_DIR']    = tmpdir
    ENV['AC_ENV_FILE_PATH'] = env_file
  end
  after { FileUtils.rm_rf(tmpdir) }

  it 'writes the JUnit report per device and exports AC_LT_TEST_RESULT_PATH' do
    calls = stub_http(ok_response('<testsuite/>'))
    test_results('B1', 'Pixel 7', 'u', 'k')

    folder = File.join(tmpdir, 'test-results')
    expect(File.read(File.join(folder, 'Pixel 7.xml'))).to eq('<testsuite/>')
    expect(File.read(env_file)).to eq("AC_LT_TEST_RESULT_PATH=#{folder}\n")
    expect(calls.first[:req]).to be_a(Net::HTTP::Get)
    expect(calls.first[:req].path).to eq('/mobile-automation/api/v1/framework/builds/B1/report?encoder=false')
  end

  it 'reuses an existing test-results folder' do
    FileUtils.mkdir_p(File.join(tmpdir, 'test-results'))
    stub_http(ok_response('<x/>'))
    expect { test_results('B1', 'dev', 'u', 'k') }.not_to raise_error
  end

  it 'aborts when the report request fails' do
    stub_http(error_response)
    expect { test_results('B1', 'dev', 'u', 'k') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Failed to fetch test results for build B1'))
  end

  it 'aborts when AC_OUTPUT_DIR is missing' do
    ENV.delete('AC_OUTPUT_DIR')
    allow(Net::HTTP).to receive(:start)
    expect { test_results('B1', 'dev', 'u', 'k') }.to raise_error(SystemExit)
    expect(Net::HTTP).not_to have_received(:start)
  end

  it 'aborts when AC_ENV_FILE_PATH is empty' do
    ENV['AC_ENV_FILE_PATH'] = ''
    stub_http(ok_response('<x/>'))
    expect { test_results('B1', 'dev', 'u', 'k') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Missing AC_ENV_FILE_PATH.'))
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_status' do
  before do
    allow($stdout).to receive(:puts)
    allow(self).to receive(:sleep)
    allow(self).to receive(:test_results)
  end

  def status_body(status, build_id = 'B1')
    { data: { status_ind: status, build_id: build_id } }.to_json
  end

  it 'fetches results once the build has finished' do
    calls = stub_http(ok_response(status_body('completed')))
    check_status('B1', 'Pixel', 60, 'u', 'k')

    expect(calls.first[:req].path).to eq('/mobile-automation/api/v1/builds/B1')
    expect(self).to have_received(:test_results).with('B1', 'Pixel', 'u', 'k')
    expect(self).not_to have_received(:sleep)
  end

  it 'reports a failed plan and still fetches results' do
    stub_http(ok_response(status_body('failed')))
    check_status('B1', 'Pixel', 60, 'u', 'k')
    expect(self).to have_received(:test_results)
    expect($stdout).to have_received(:puts).with(include('Test plan failed for build ID: B1'))
  end

  it 'skips fetching results when the response has no build_id' do
    stub_http(ok_response(status_body('completed', nil)))
    check_status('B1', 'Pixel', 60, 'u', 'k')
    expect(self).not_to have_received(:test_results)
  end

  it 'polls again while the build is queued or running' do
    calls = stub_http(ok_response(status_body('queued')), ok_response(status_body('running')),
                      ok_response(status_body('completed')))
    check_status('B1', 'Pixel', 60, 'u', 'k')
    expect(calls.size).to eq(3)
    expect(self).to have_received(:sleep).with(10).twice
  end

  it 'aborts with "Plan timed out" when polling exhausts the timeout' do
    stub_http(ok_response(status_body('running')))
    expect { check_status('B1', 'Pixel', 20, 'u', 'k') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Plan timed out'))
  end

  it 'aborts immediately without a request when the timeout is zero' do
    allow(Net::HTTP).to receive(:start)
    expect { check_status('B1', 'Pixel', 0, 'u', 'k') }.to raise_error(SystemExit)
    expect(Net::HTTP).not_to have_received(:start)
  end

  it 'aborts when the status request fails' do
    stub_http(error_response)
    expect { check_status('B1', 'Pixel', 60, 'u', 'k') }.to raise_error(SystemExit)
    expect($stdout).to have_received(:puts).with(include('Failed to fetch test results for build B1'))
  end

  it 'raises with context when the response has no data' do
    stub_http(ok_response('{"message":"not found"}'))
    expect { check_status('B1', 'Pixel', 60, 'u', 'k') }.to raise_error(RuntimeError, /build B1: missing 'data'/)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_status_for_all_builds' do
  it 'checks every successful build with its device and skips the rest' do
    checked = Queue.new
    allow(self).to receive(:check_status) { |*args| checked << args }
    build_result = { buildId: ['B1', '', 'B3'], status: %w[Success Success Failed], device: %w[D1 D2 D3] }

    check_status_for_all_builds(build_result, 60, 'u', 'k')

    expect(Array.new(checked.size) { checked.pop }).to eq([['B1', 'D1', 60, 'u', 'k']])
  end

  it 'does nothing when there are no builds' do
    allow(self).to receive(:check_status)
    check_status_for_all_builds({ buildId: [], status: [], device: [] }, 60, 'u', 'k')
    expect(self).not_to have_received(:check_status)
  end

  it 'propagates an abort from a build check' do
    allow(self).to receive(:check_status) { exit 0 }
    expect do
      check_status_for_all_builds({ buildId: ['B1'], status: ['Success'], device: ['D1'] }, 60, 'u', 'k')
    end.to raise_error(SystemExit)
  end

  it 'raises with context when the build result has no buildId list' do
    expect { check_status_for_all_builds({}, 60, 'u', 'k') }.to raise_error(RuntimeError, /missing 'buildId' list/)
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
