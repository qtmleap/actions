require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "yaml"
require "uri"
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

  # Answers like GitHub: filters and pages are applied to one set of records, so a test describes the
  # records (or one broken answer) and not the requests the code happens to make.
  class FakeApi
    attr_reader :posts, :gets
    attr_accessor :before_get

    def initialize(&answer)
      @answer = answer
      @posts = []
      @gets = []
    end

    def get(path)
      @gets << path
      before_get&.call(path, @gets)
      route, query = path.split("?", 2)
      value = @answer.call(route, URI.decode_www_form(query.to_s).to_h)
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
             event: "push", created_at: "2026-12-29T07:32:35Z", head_branch: "develop", head_sha: SHA, repository: { full_name: REPO }, pull_requests: [] }
    @attempts = { 1 => [job(1, "Verify merge", "success"), job(2, DEPLOY, "timeout")] }
    @notes = Hash.new { |notes, id| notes[id] = [] }
    @notes[2] = [TIMEOUT]
    @newer = []
    @pending = []
    @pulls = {}
    @broken = {}
  end

  def job(id, name, kind, label: "xcode-27", attempt: 1)
    ran = { runner_id: 7, runner_name: "GitHub Actions 7", steps: [{ name: "Set up job" }] }
    idle = { runner_id: 0, runner_name: "", steps: [] }
    facts = case kind
            when "timeout", "cancelled" then idle.merge(conclusion: "cancelled")
            when "started" then ran.merge(conclusion: "cancelled")
            when "skipped" then idle.merge(conclusion: "skipped", runner_id: nil, runner_name: nil)
            else ran.merge(conclusion: kind)
            end
    { id: id, run_id: RUN, run_attempt: attempt, name: name, status: "completed", labels: [label] }.merge(facts)
  end

  def integration_pull
    @run.merge!(path: INTEGRATION, event: "pull_request", head_branch: "feat/a&b", pull_requests: [{ number: 12 }])
    @pulls[12] = { number: 12, state: "open", head: { sha: SHA } }
  end

  def page(records, key, query)
    offset = (query.fetch("page", "1").to_i - 1) * 100
    { "total_count" => records.length, key => records[offset, 100] || [] }
  end

  def answer(route, query)
    base = "repos/#{REPO}"
    kind = case route
           when "#{base}/actions/runs/#{RUN}" then :run
           when %r{\A#{base}/actions/runs/#{RUN}/attempts/(\d+)/jobs\z} then :jobs
           when %r{\A#{base}/check-runs/(\d+)/annotations\z} then :notes
           when "#{base}/actions/workflows/9/runs" then query.key?("status") ? :waiting : :history
           when %r{\A#{base}/pulls/(\d+)\z} then :pull
           else raise "Unexpected request #{route}"
           end
    number = Regexp.last_match && Regexp.last_match[1].to_i
    if @broken.key?(kind)
      broken = @broken[kind]
      return broken.respond_to?(:call) ? broken.call(query, number) : broken
    end
    case kind
    when :run then @run
    when :jobs then page(@attempts.fetch(number), "jobs", query)
    when :notes then @notes[number].map { |text| { annotation_level: "failure", message: text } }
    when :waiting then page(@pending, "workflow_runs", query)
    when :pull then @pulls.fetch(number)
    when :history
      # Runs without a branch or event of their own belong to the branch and event of the run under test.
      records = @newer.map { |other| { head_branch: @run[:head_branch], event: @run[:event] }.merge(other) } + [@run]
      records = records.select { |other| [nil, other[:head_branch]].include?(query["branch"]) && [nil, other[:event]].include?(query["event"]) }
      page(records, "workflow_runs", query)
    end
  end

  def api
    @api ||= FakeApi.new { |route, query| answer(route, query) }
  end

  def retry_run(attempt: 1, max_attempts: 10, per_branch: [INTEGRATION])
    Hosted::Retry.new(api: api, repository: REPO, run_id: RUN, attempt: attempt, workflows: [INTEGRATION, DEPLOYMENT],
      per_branch_workflows: per_branch, label: "xcode-27", max_attempts: max_attempts, sleeper: ->(_) {}).call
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
    @attempts = { 9 => @attempts[1].each { |entry| entry[:run_attempt] = 9 } }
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

  # develop #35 timed out, master #36 uploaded. Both ship the same app, so #35 must not follow.
  def test_newer_deployment_of_another_branch_or_event_is_not_overtaken
    [{ head_branch: "master" }, { head_branch: "master", status: "in_progress" }, { head_branch: "master", conclusion: "cancelled" },
     { event: "workflow_dispatch" }].each do |other|
      setup
      @api = nil
      @newer = [{ id: 501, run_number: 36 }.merge(other)]
      assert_refused(/newer run/)
    end
  end

  def test_older_runs_of_other_branches_and_events_do_not_block_a_deployment
    @newer = [{ id: 499, run_number: 34, head_branch: "master" }, { id: 498, run_number: 33, event: "workflow_dispatch" }]
    assert_retried
  end

  def test_unfiltered_history_must_be_complete
    @newer = [{ id: 498, run_number: 33, event: "workflow_dispatch" }]
    # The missing record may be the newer deployment of the other branch.
    @broken = { history: ->(query, _) { page([@run] + @newer, "workflow_runs", query).merge("total_count" => 3) } }
    assert_undecided(/Incomplete/)
  end

  def test_integration_is_superseded_only_within_its_branch_and_event
    integration_pull
    @newer = [{ id: 501, run_number: 36, head_branch: "feat/other" }, { id: 502, run_number: 37, event: "push" }]
    assert_retried
    @api = nil
    @newer << { id: 503, run_number: 38 }
    assert_refused(/same branch/)
  end

  # Forgetting the setting may cost a retry but never lets a run overtake another branch.
  def test_every_workflow_is_checked_across_branches_unless_listed
    integration_pull
    @newer = [{ id: 501, run_number: 36, head_branch: "feat/other" }]
    assert_refused(/newer run/, per_branch: [])
    assert_undecided(/per-branch/, per_branch: [".github/workflows/other.yaml"])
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
    %i[run jobs notes history waiting].each do |kind|
      [Hosted::Error.new("GitHub API returned 500"), {}, [], nil].each do |bad|
        next if bad == [] && kind == :notes # No note is an ordinary refusal, tested above.
        setup
        @api = nil
        @broken = { kind => bad }
        assert_undecided
      end
    end
  end

  def test_job_from_another_attempt_reruns_nothing
    @run[:run_attempt] = 2
    @attempts[2] = @attempts[1]
    assert_undecided(/another attempt/, attempt: 2)
  end

  # Every list must hold exactly total_count different records, whatever page or list it is.
  def test_incomplete_or_inconsistent_lists_rerun_nothing
    run = { id: RUN, run_number: 35 }
    {
      "one of two runs" => { history: { total_count: 2, workflow_runs: [run] } },
      "positive count without runs" => { history: { total_count: 1, workflow_runs: [] } },
      "count below the records" => { history: { total_count: 0, workflow_runs: [run] } },
      "missing count" => { history: { workflow_runs: [run] } },
      "same run twice" => { history: { total_count: 2, workflow_runs: [run, run] } },
      "same run twice counted once" => { history: { total_count: 1, workflow_runs: [run, run] } },
      "total that grows on page 2" => { history: ->(query, _) {
        filler = (0...100).map { |number| { id: 5000 + number, run_number: 1 } }
        page(filler + [run], "workflow_runs", query).merge("total_count" => query["page"] == "1" ? 101 : 102)
      } },
      "history without this run" => { history: { total_count: 1, workflow_runs: [{ id: 1, run_number: 2 }] } },
      "empty history" => { history: { total_count: 0, workflow_runs: [] } },
      "waiting run left out" => { waiting: { total_count: 1, workflow_runs: [] } },
      "one of three jobs left out" => { jobs: { total_count: 3, jobs: @attempts[1] } }
    }.each do |name, broken|
      setup
      @api = nil
      @broken = broken
      assert_raises(Hosted::Error, name) { retry_run }
      assert_empty api.posts, name
    end
  end

  def test_all_pages_are_read_before_a_run_counts_as_newest
    others = (0...110).map { |number| { id: 5000 + number, run_number: 1 } }
    @broken = { history: ->(query, _) { page([@run] + others + [{ id: 501, run_number: 36 }], "workflow_runs", query) } }
    assert_refused(/newer run/)
  end

  def test_a_list_that_changes_between_pages_is_read_again_from_the_start
    older = (0...105).map { |number| { id: 5000 + number, run_number: 1 } }
    lists = [[@run] + older, [{ id: 501, run_number: 36 }, @run] + older]
    # The new run arrives after page 1 was served, so page 2 belongs to a longer list.
    seen = 0
    @broken = { history: ->(query, _) { page(lists[(seen += 1) == 1 ? 0 : 1], "workflow_runs", query) } }
    assert_refused(/newer run/)
  end

  def test_a_list_that_never_settles_reruns_nothing
    calls = 0
    @broken = { history: ->(query, _) { page([@run], "workflow_runs", query).merge("total_count" => 100 + (calls += 1)) } }
    assert_undecided(/Incomplete/)
    assert_operator calls, :<=, 5
  end

  def guard(attempt: 2, **overrides)
    Hosted::RerunGuard.verify!(**{ api: api, repository: REPO, run_id: RUN, attempt: attempt, sha: SHA, branch: "develop",
                                   workflow: DEPLOYMENT, job_name: DEPLOY, label: "xcode-27", sleeper: ->(_) {} }.merge(overrides))
  end

  def test_guard_accepts_only_unstarted_earlier_attempts
    @run.merge!(run_attempt: 3, status: "in_progress")
    @attempts[2] = [job(11, "Verify merge", "success", attempt: 2), job(12, DEPLOY, "timeout", attempt: 2)]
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
      "api error" => -> { @broken = { notes: Hosted::Error.new("GitHub API returned 403") } },
      "history that hides a run" => -> { @broken = { history: { total_count: 2, workflow_runs: [{ id: RUN, run_number: 35 }] } } }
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

  # Attempt 2 uploaded, but GitHub answers its endpoint with the records of attempt 1.
  def test_guard_refuses_stale_records_of_another_attempt
    @run.merge!(run_attempt: 3, status: "in_progress")
    @attempts[2] = @attempts[1]
    assert_match(/another attempt/, assert_raises(Hosted::Error) { guard(attempt: 3) }.message)
  end

  def test_guard_refuses_one_deploy_job_id_for_two_attempts
    @run.merge!(run_attempt: 3, status: "in_progress")
    @attempts[2] = [job(11, "Verify merge", "success", attempt: 2), job(2, DEPLOY, "timeout", attempt: 2)]
    assert_match(/reuses/, assert_raises(Hosted::Error) { guard(attempt: 3) }.message)
  end

  # Musicfin run 52454349326: "Re-run failed jobs" lists finished jobs again under a new id and the new
  # attempt number, and keeps their first start time and runner.
  def test_jobs_carried_over_by_a_rerun_are_accepted
    @run.merge!(run_attempt: 4, status: "in_progress")
    [2, 3].each do |attempt|
      @attempts[attempt] = [job(attempt * 10, "Verify merge", "success", attempt: attempt), job(attempt * 10 + 1, DEPLOY, "timeout", attempt: attempt)]
      @notes[attempt * 10 + 1] = [TIMEOUT]
    end
    assert guard(attempt: 4)
  end

  # A retry that is queued behind a newer deployment must not upload the older revision afterwards.
  def test_guard_refuses_an_older_run_after_a_newer_one_finished
    @run.merge!(run_attempt: 2, status: "in_progress")
    @newer = [{ id: 501, run_number: 36, status: "completed", conclusion: "success" }]
    assert_match(/newer run/, assert_raises(Hosted::Error) { guard }.message)
  end

  def test_guard_refuses_after_a_newer_deployment_of_another_branch_or_event
    [{ head_branch: "master", conclusion: "success" }, { event: "workflow_dispatch" }].each do |other|
      setup
      @api = nil
      @run.merge!(run_attempt: 2, status: "in_progress")
      @newer = [{ id: 501, run_number: 36 }.merge(other)]
      assert_match(/newer run/, assert_raises(Hosted::Error) { guard }.message)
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
