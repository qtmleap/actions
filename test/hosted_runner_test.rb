require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "yaml"
require_relative "../runtime/hosted_runner"

# The shapes follow real qtmleap/Musicfin runs 52473646473 (a person cancelled attempt 1, attempt 2 timed out)
# and 52473646619 (the deploy job timed out).
class HostedRunnerTest < Minitest::Test
  Hosted = SharedCI::HostedRunner
  REPO = "qtmleap/Example"
  RUN = 500
  SHA = "a" * 40
  TIMEOUT = "The job was not acquired by Runner of type hosted even after multiple attempts"
  DEPLOYMENT = ".github/workflows/deployment.yaml"
  INTEGRATION = ".github/workflows/integration.yaml"
  DEPLOY = "Deploy to TestFlight"

  class FakeApi
    attr_reader :posts, :gets
    attr_accessor :before_get

    def initialize(responses)
      @responses = responses
      @posts = []
      @gets = []
    end

    def get(path)
      @gets << path
      before_get&.call(path, @gets)
      value = @responses.fetch(path) { raise Hosted::Error, "GitHub API returned 404 for #{path}" }
      raise value if value.is_a?(Exception)
      JSON.parse(JSON.generate(value))
    end

    def post(path)
      @posts << path
      true
    end
  end

  def setup
    @run = { id: RUN, run_attempt: 1, run_number: 35, workflow_id: 9, status: "completed", conclusion: "failure", path: DEPLOYMENT,
             event: "push", head_branch: "develop", head_sha: SHA, repository: { full_name: REPO }, pull_requests: [] }
    @attempts = { 1 => [job(1, "Verify merge", "success"), job(2, DEPLOY, "timeout")] }
    @notes = Hash.new { |notes, id| notes[id] = [] }
    @notes[2] = [TIMEOUT]
    @newer = []
    @pending = []
    @pulls = {}
    @overrides = {}
  end

  def job(id, name, kind, label: "xcode-27")
    ran = { runner_id: 7, runner_name: "GitHub Actions 7", steps: [{ name: "Set up job" }] }
    idle = { runner_id: 0, runner_name: "", steps: [] }
    facts = case kind
            when "timeout", "cancelled" then idle.merge(conclusion: "cancelled")
            when "started" then ran.merge(conclusion: "cancelled")
            when "skipped" then idle.merge(conclusion: "skipped", runner_id: nil, runner_name: nil)
            else ran.merge(conclusion: kind)
            end
    { id: id, run_id: RUN, name: name, status: "completed", labels: [label] }.merge(facts)
  end

  def integration_pull
    @run.merge!(path: INTEGRATION, event: "pull_request", head_branch: "feat/a&b", pull_requests: [{ number: 12 }])
    @pulls[12] = { number: 12, state: "open", head: { sha: SHA } }
  end

  def api
    base = "repos/#{REPO}"
    branch = CGI.escape(@run[:head_branch])
    responses = { "#{base}/actions/runs/#{RUN}" => @run }
    @attempts.each { |number, jobs| responses["#{base}/actions/runs/#{RUN}/attempts/#{number}/jobs?per_page=100&page=1"] = { total_count: jobs.length, jobs: jobs } }
    @attempts.values.flatten.each { |entry| responses["#{base}/check-runs/#{entry[:id]}/annotations?per_page=100"] = @notes[entry[:id]].map { |text| { annotation_level: "failure", message: text } } }
    responses["#{base}/actions/workflows/9/runs?branch=#{branch}&event=#{@run[:event]}&per_page=100"] = { workflow_runs: @newer + [@run] }
    responses["#{base}/actions/workflows/9/runs?status=pending&per_page=100"] = { workflow_runs: @pending }
    @pulls.each { |number, pull| responses["#{base}/pulls/#{number}"] = pull }
    @api ||= FakeApi.new(responses.merge(@overrides))
  end

  def retry_run(attempt: 1, max_attempts: 10)
    Hosted::Retry.new(api: api, repository: REPO, run_id: RUN, attempt: attempt, workflows: [INTEGRATION, DEPLOYMENT],
      label: "xcode-27", max_attempts: max_attempts).call
  end

  def assert_retried(**options)
    result = retry_run(**options)
    assert result.rerun, result.reason
    assert_equal ["repos/#{REPO}/actions/runs/#{RUN}/rerun-failed-jobs"], api.posts
  end

  def assert_refused(pattern, **options)
    result = retry_run(**options)
    refute result.rerun
    assert_match pattern, result.reason
    assert_empty api.posts
  end

  def assert_undecided(pattern = //, **options)
    error = assert_raises(Hosted::Error) { retry_run(**options) }
    assert_match pattern, error.message
    assert_empty api.posts
  end

  def test_timeout_only_is_retried
    @attempts[1] << job(3, "Skipped by needs", "skipped")
    assert_retried
  end

  def test_timeout_with_a_correlation_id_is_retried
    @notes[2] = ["#{TIMEOUT}\nInternal server error. Correlation ID: c62ec5b0-e15f-4091-a24e-dad5bb31b859"]
    assert_retried
  end

  def test_open_pull_request_at_the_same_head_is_retried
    integration_pull
    assert_retried
  end

  def test_every_unacquired_job_is_retried_together
    @attempts[1] << job(3, "Unit Tests", "timeout")
    @notes[3] = [TIMEOUT]
    assert_retried
  end

  def test_human_cancel_is_refused
    @notes[2] = ["The run was canceled by @someone."]
    assert_refused(/other than a missing/)
  end

  def test_concurrency_cancel_is_refused
    @notes[2] = ["Canceling since a higher priority waiting request for deployment exists"]
    assert_refused(/other than a missing/)
  end

  def test_timeout_mixed_with_a_human_cancel_is_refused
    @attempts[1] << job(3, "Unit Tests", "cancelled")
    @notes[3] = ["The run was canceled by @someone."]
    assert_refused(/Unit Tests/)
  end

  def test_timeout_note_beside_a_cancel_note_on_one_job_is_refused
    @notes[2] << "The run was canceled by @someone."
    assert_refused(/other than a missing/)
  end

  def test_cancelled_job_without_the_note_is_refused
    @notes[2] = []
    assert_refused(/other than a missing/)
  end

  def test_real_failure_mixed_with_a_timeout_is_refused
    @attempts[1] << job(3, "Workflow & Policy", "failure")
    assert_refused(/Workflow & Policy.*failure/)
  end

  def test_each_part_of_the_signature_is_required
    { runner_id: 7, runner_name: "GitHub Actions 7", steps: [{ name: "Set up job" }], labels: ["ubuntu-latest"], conclusion: "failure" }.each do |key, value|
      setup
      @api = nil
      @attempts[1][1][key] = value
      assert_refused(/other than a missing/)
    end
  end

  def test_attempt_below_the_limit_is_retried_and_the_limit_is_refused
    @run[:run_attempt] = 9
    @attempts = { 9 => @attempts[1] }
    assert_retried(attempt: 9)
    @api = nil
    @run[:run_attempt] = 10
    @attempts = { 10 => @attempts[9] }
    assert_refused(/limit of 10/, attempt: 10)
  end

  def test_only_the_attempt_that_raised_the_event_is_considered
    @run[:run_attempt] = 2
    assert_refused(/no longer the current attempt/)
    @api = nil
    @run.merge!(run_attempt: 1, status: "in_progress")
    assert_refused(/active again/)
  end

  def test_attempt_started_during_the_decision_is_refused
    api.before_get = lambda do |path, gets|
      @run[:run_attempt] = 2 if path.end_with?("/runs/#{RUN}") && gets.count(path) == 2
    end
    assert_refused(/no longer the current attempt/)
  end

  def test_superseded_push_is_refused
    @newer = [{ id: 501, run_number: 36 }]
    assert_refused(/newer run/)
  end

  def test_waiting_deployment_of_another_branch_is_not_displaced
    @pending = [{ id: 499, run_number: 34 }]
    assert_refused(/waiting/)
  end

  def test_pull_request_that_moved_closed_or_is_unknown_is_refused
    [-> { @pulls[12][:head][:sha] = "b" * 40 }, -> { @pulls[12][:state] = "closed" }, -> { @run[:pull_requests] = [] }].each do |change|
      setup
      @api = nil
      integration_pull
      change.call
      assert_refused(/closed or has newer commits/)
    end
  end

  def test_other_workflows_and_events_are_refused
    @run[:path] = ".github/workflows/other.yaml"
    assert_refused(/not covered/)
    @api = nil
    @run.merge!(path: DEPLOYMENT, event: "workflow_dispatch")
    assert_refused(/Only push/)
  end

  def test_any_api_error_or_missing_data_reruns_nothing
    base = "repos/#{REPO}"
    [
      "#{base}/actions/runs/#{RUN}", "#{base}/actions/runs/#{RUN}/attempts/1/jobs?per_page=100&page=1", "#{base}/check-runs/2/annotations?per_page=100",
      "#{base}/actions/workflows/9/runs?branch=develop&event=push&per_page=100", "#{base}/actions/workflows/9/runs?status=pending&per_page=100"
    ].each do |path|
      [Hosted::Error.new("GitHub API returned 500"), {}, [], nil].each do |bad|
        next if bad == [] && path.include?("annotations") # No note is an ordinary refusal, tested above.
        setup
        @api = nil
        @overrides = { path => bad }
        assert_undecided
      end
    end
  end

  def test_incomplete_job_list_and_missing_history_rerun_nothing
    @overrides = { "repos/#{REPO}/actions/runs/#{RUN}/attempts/1/jobs?per_page=100&page=1" => { total_count: 3, jobs: @attempts[1] } }
    assert_undecided(/Incomplete/)
    @api = nil
    @overrides = { "repos/#{REPO}/actions/workflows/9/runs?branch=develop&event=push&per_page=100" => { workflow_runs: [{ id: 1, run_number: 2 }] } }
    assert_undecided(/missing from its workflow history/)
  end

  def guard(attempt: 2, **overrides)
    Hosted::RerunGuard.verify!(**{ api: api, repository: REPO, run_id: RUN, attempt: attempt, sha: SHA, branch: "develop",
                                   workflow: DEPLOYMENT, job_name: DEPLOY, label: "xcode-27" }.merge(overrides))
  end

  def test_guard_accepts_only_unstarted_earlier_attempts
    @run.merge!(run_attempt: 3, status: "in_progress")
    @attempts[2] = [job(11, "Verify merge", "success"), job(12, DEPLOY, "timeout")]
    @notes[12] = [TIMEOUT]
    assert guard(attempt: 3)
    # One started attempt anywhere in the history is enough to refuse, even behind a later timeout.
    @api = nil
    @attempts[1][1] = job(2, DEPLOY, "started")
    assert_match(/Attempt 1 may have started/, assert_raises(Hosted::Error) { guard(attempt: 3) }.message)
  end

  def test_guard_refuses_cancel_failure_skip_success_and_missing_or_ambiguous_jobs
    @run.merge!(run_attempt: 2, status: "in_progress")
    cases = {
      "human cancel" => -> { @notes[2] = ["The run was canceled by @someone."] },
      "started then cancelled" => -> { @attempts[1][1] = job(2, DEPLOY, "started") },
      "failure" => -> { @attempts[1][1] = job(2, DEPLOY, "failure") },
      "success" => -> { @attempts[1][1] = job(2, DEPLOY, "success") },
      "skipped" => -> { @attempts[1][1] = job(2, DEPLOY, "skipped") },
      "missing" => -> { @attempts[1].pop },
      "duplicate" => -> { @attempts[1] << job(2, DEPLOY, "timeout") },
      "superseded" => -> { @newer = [{ id: 501, run_number: 36 }] },
      "other commit" => -> { @run[:head_sha] = "b" * 40 },
      "other attempt" => -> { @run[:run_attempt] = 3 },
      "api error" => -> { @overrides = { "repos/#{REPO}/check-runs/2/annotations?per_page=100" => Hosted::Error.new("GitHub API returned 403") } }
    }
    assert guard
    cases.each do |name, change|
      setup
      @api = nil
      @run.merge!(run_attempt: 2, status: "in_progress")
      change.call
      assert_raises(Hosted::Error, name) { guard }
    end
  end

  def test_guard_does_not_accept_a_first_attempt
    assert_raises(Hosted::Error) { guard(attempt: 1) }
  end

  def test_reasons_cannot_inject_markup_or_workflow_commands
    @attempts[1] << job(3, "x\n::set-output::<img src=x>`", "failure")
    result = retry_run
    refute_match(/[\n<>`:]{1}set-output|\n/, result.reason)
  end

  def test_transient_reads_are_repeated_but_a_rerun_request_never_is
    calls = Hash.new(0)
    api = Hosted::Api.new(token: "test", sleeper: ->(_) {})
    api.define_singleton_method(:request) do |type, _|
      calls[type] += 1
      raise Errno::ECONNRESET if type == Net::HTTP::Post || calls[type] < 3
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.define_singleton_method(:body) { "{}" }
      response
    end
    assert_equal({}, api.get("x"))
    assert_raises(Hosted::Error) { api.post("x") }
    assert_equal({ Net::HTTP::Get => 3, Net::HTTP::Post => 1 }, calls)
    assert_raises(Hosted::Error) { Hosted::Api.new(token: "") }
  end

  def test_command_fails_closed_without_touching_the_network
    Dir.mktmpdir do |dir|
      summary = File.join(dir, "summary")
      env = { "GITHUB_STEP_SUMMARY" => summary, "GITHUB_REPOSITORY" => REPO, "RETRY_GITHUB_TOKEN" => "sentinel", "RETRY_RUN_ID" => "1; echo x",
              "RETRY_RUN_ATTEMPT" => "1", "RETRY_WORKFLOWS" => DEPLOYMENT, "RETRY_RUNNER_LABEL" => "xcode-27", "RETRY_MAX_ATTEMPTS" => "10" }
      output, status = Open3.capture2e(env, RbConfig.ruby, File.expand_path("../runtime/retry_cli.rb", __dir__))
      refute status.success?
      refute_includes output, "sentinel"
      assert_includes File.read(summary), "Invalid run id"
    end
  end

  def test_action_passes_inputs_through_the_environment_and_never_checks_out
    action = YAML.safe_load(File.read(File.expand_path("../actions/retry-unacquired/action.yml", __dir__)))
    steps = action.dig("runs", "steps")
    assert_equal 1, steps.length
    refute steps.first.key?("uses")
    refute_includes steps.first.fetch("run"), "${{"
  end
end
