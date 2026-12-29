# frozen_string_literal: true
require "json"
require "net/http"
require "time"

module SharedCI
  # GitHub cancels a job after about 15 minutes when no hosted runner is available. Such a job never ran,
  # so running it again cannot repeat a side effect. This file is the only place that decides what counts
  # as "never ran": Retry uses it to rerun a run, RerunGuard uses it to let a rerun deploy.
  # Anything missing, malformed or ambiguous raises Error, and callers must treat Error as "no".
  module HostedRunner
    class Error < StandardError; end

    # GitHub may append a line such as "Internal server error. Correlation ID: ...".
    TIMEOUT = /\AThe job was not acquired by Runner of type hosted even after multiple attempts\.?\s*(?:\n|\z)/
    CANCELLED = /\bcancel(?:l?ed|l?ing|lation)\b/i
    SHA = /\A[0-9a-f]{40}\z/
    REPOSITORY = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}
    WORKFLOW = %r{\A\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml\z}
    PER_PAGE = 100
    MAX_PAGES = 10
    LIST_TRIES = 3
    # GitHub allows 50 reruns of one run.
    MAX_RUN_ATTEMPT = 51

    class Api
      TRANSIENT = [SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError].freeze

      def initialize(token:, tries: 3, sleeper: ->(seconds) { sleep(seconds) })
        @token = token.to_s
        raise Error, "GitHub token is missing" if @token.empty?
        @tries = tries
        @sleeper = sleeper
      end

      def get(path)
        attempt = 0
        begin
          attempt += 1
          response = request(Net::HTTP::Get, path)
          raise Error, "GitHub API returned #{response.code} for #{path.split('?').first}" unless response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPServerError)
          raise IOError, "HTTP #{response.code}" if response.is_a?(Net::HTTPServerError)
          JSON.parse(response.body)
        rescue *TRANSIENT => error
          raise Error, "GitHub API is unavailable for #{path.split('?').first} (#{error.class})" if attempt >= @tries
          @sleeper.call(attempt * 5)
          retry
        rescue JSON::ParserError
          raise Error, "GitHub API returned invalid JSON for #{path.split('?').first}"
        end
      end

      # Never repeated: a lost response does not prove that the rerun was refused.
      def post(path)
        response = request(Net::HTTP::Post, path)
        raise Error, "GitHub API returned #{response.code} for #{path}" unless response.is_a?(Net::HTTPSuccess)
        true
      rescue *TRANSIENT => error
        raise Error, "GitHub API is unavailable for #{path} (#{error.class})"
      end

      private

      def request(type, path)
        uri = URI("https://api.github.com/#{path}")
        message = type.new(uri)
        message["Authorization"] = "Bearer #{@token}"
        message["Accept"] = "application/vnd.github+json"
        message["X-GitHub-Api-Version"] = "2022-11-28"
        Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) { |http| http.request(message) }
      end
    end

    # Read-only questions about one run, shared by Retry and RerunGuard.
    # Each answer describes the moment of the request. Concurrency groups, not these reads, keep runs apart.
    class Evidence
      def initialize(api:, repository:, run_id:, label:, sleeper: ->(seconds) { sleep(seconds) })
        raise Error, "Invalid repository" unless repository.is_a?(String) && repository.match?(REPOSITORY)
        raise Error, "Invalid run id" unless run_id.is_a?(Integer) && run_id.positive?
        raise Error, "Invalid runner label" unless label.is_a?(String) && label.match?(/\A[A-Za-z0-9_.-]+\z/)
        @api = api
        @repository = repository
        @run_id = run_id
        @label = label
        @sleeper = sleeper
      end

      def run
        run = @api.get("repos/#{@repository}/actions/runs/#{@run_id}")
        valid = run.is_a?(Hash) && run["id"] == @run_id && run.dig("repository", "full_name") == @repository &&
          %w[run_attempt run_number workflow_id].all? { |key| run[key].is_a?(Integer) && run[key].positive? } &&
          %w[status path event head_branch created_at].all? { |key| run[key].is_a?(String) && !run[key].empty? } &&
          run["head_sha"].is_a?(String) && run["head_sha"].match?(SHA)
        raise Error, "Malformed workflow run" unless valid
        run
      end

      def jobs(attempt)
        items = records("repos/#{@repository}/actions/runs/#{@run_id}/attempts/#{attempt}/jobs?", "jobs")
        raise Error, "Attempt #{attempt} has no jobs" if items.empty?
        valid = items.all? do |job|
          job["run_id"] == @run_id && job["id"].is_a?(Integer) && job["id"].positive? && job["name"].is_a?(String) &&
            job["status"].is_a?(String) && job["steps"].is_a?(Array) && job["labels"].is_a?(Array) &&
            job.key?("runner_id") && job.key?("runner_name") && job.key?("conclusion")
        end
        raise Error, "Malformed jobs for attempt #{attempt}" unless valid
        # "Re-run failed jobs" lists the finished jobs again with a new id and the new attempt number, so this
        # holds for every job. Anything else is the record of another attempt and proves nothing about this one.
        raise Error, "Attempt #{attempt} was answered with jobs of another attempt" unless items.all? { |job| job["run_attempt"] == attempt }
        raise Error, "Attempt #{attempt} has unfinished jobs" unless items.all? { |job| job["status"] == "completed" }
        items
      end

      # A cancelled job can have a runner but no recorded step, or no runner because a person cancelled it.
      # Only all four facts together prove that GitHub never found a machine.
      def never_acquired?(job)
        return false unless job["conclusion"] == "cancelled" && job["labels"].include?(@label) && job["steps"].empty? &&
          [nil, 0].include?(job["runner_id"]) && [nil, ""].include?(job["runner_name"])
        messages = annotations(job["id"])
        messages.any? { |message| message.match?(TIMEOUT) } && messages.none? { |message| message.match?(CANCELLED) }
      end

      # Any later run of the workflow counts, whatever its branch, event or state: branches often ship to the same
      # app. per_branch narrows this for workflows without side effects. Asking only for runs created around or
      # after this one keeps the list short enough to be read completely.
      def newer_run?(run, per_branch: false)
        since = (Time.iso8601(run["created_at"]) - 600).utc.iso8601
        scope = per_branch ? { branch: run["head_branch"], event: run["event"] } : {}
        listed = workflow_runs(run, scope.merge(created: ">=#{since}"))
        raise Error, "The run is missing from its workflow history" unless listed.any? { |other| other["id"] == run["id"] }
        listed.any? { |other| other["run_number"] > run["run_number"] }
      rescue ArgumentError
        raise Error, "Malformed workflow run"
      end

      # Without `queue: max` a concurrency group keeps one waiting run, and a rerun would push it out. A run may
      # start waiting right after this answer, so the caller's group must use `queue: max` as well.
      def waiting_run?(run)
        workflow_runs(run, status: "pending").any? { |other| other["id"] != run["id"] }
      end

      def current_pull?(run)
        numbers = run["pull_requests"]
        raise Error, "Malformed pull request list" unless numbers.is_a?(Array) && numbers.all? { |pull| pull.is_a?(Hash) && pull["number"].is_a?(Integer) }
        numbers.map { |pull| pull["number"] }.uniq.any? do |number|
          pull = @api.get("repos/#{@repository}/pulls/#{number}")
          raise Error, "Malformed pull request" unless pull.is_a?(Hash) && pull["number"] == number && pull["state"].is_a?(String) && pull["head"].is_a?(Hash)
          pull["state"] == "open" && pull["head"]["sha"] == run["head_sha"]
        end
      end

      def rerun_failed_jobs!
        @api.post("repos/#{@repository}/actions/runs/#{@run_id}/rerun-failed-jobs")
      end

      private

      def annotations(check_run_id)
        items = @api.get("repos/#{@repository}/check-runs/#{check_run_id}/annotations?per_page=#{PER_PAGE}")
        valid = items.is_a?(Array) && items.length < PER_PAGE && items.all? { |item| item.is_a?(Hash) && item["message"].is_a?(String) }
        raise Error, "Malformed annotations" unless valid
        items.map { |item| item["message"] }
      end

      def workflow_runs(run, query)
        items = records("repos/#{@repository}/actions/workflows/#{run['workflow_id']}/runs?#{URI.encode_www_form(query)}&", "workflow_runs")
        raise Error, "Malformed workflow run list" unless items.all? { |item| item["run_number"].is_a?(Integer) }
        items
      end

      # All records or an error. A run that appears between two pages changes total_count or repeats a record;
      # the list is then read again from page 1, and refused when it does not settle.
      def records(prefix, key)
        LIST_TRIES.times do |index|
          @sleeper.call(index * 2) if index.positive?
          items = complete_list(prefix, key)
          return items if items
        end
        raise Error, "Incomplete #{key} list"
      end

      def complete_list(prefix, key)
        items = []
        total = nil
        (1..MAX_PAGES).each do |page|
          response = @api.get("#{prefix}per_page=#{PER_PAGE}&page=#{page}")
          batch = response.is_a?(Hash) ? response[key] : nil
          valid = batch.is_a?(Array) && batch.all? { |item| item.is_a?(Hash) && item["id"].is_a?(Integer) } &&
            response["total_count"].is_a?(Integer)
          raise Error, "Malformed #{key} list" unless valid
          total ||= response["total_count"]
          return nil unless response["total_count"] == total
          items.concat(batch)
          next if batch.length == PER_PAGE && items.length < total
          return items.length == total && items.map { |item| item["id"] }.uniq.length == total ? items : nil
        end
        raise Error, "Too many #{key}"
      end
    end

    # Decides whether the attempt that raised a workflow_run event may be rerun, and reruns it.
    class Retry
      Result = Struct.new(:rerun, :reason)

      def initialize(api:, repository:, run_id:, attempt:, workflows:, label:, per_branch_workflows: [], max_attempts: 10, **evidence)
        raise Error, "Invalid run attempt" unless attempt.is_a?(Integer) && attempt.between?(1, MAX_RUN_ATTEMPT)
        raise Error, "Invalid attempt limit" unless max_attempts.is_a?(Integer) && max_attempts.between?(1, MAX_RUN_ATTEMPT)
        raise Error, "Invalid workflow list" unless workflows.is_a?(Array) && !workflows.empty? && workflows.all? { |path| path.is_a?(String) && path.match?(WORKFLOW) }
        raise Error, "Invalid per-branch workflow list" unless per_branch_workflows.is_a?(Array) && (per_branch_workflows - workflows).empty?
        @evidence = Evidence.new(api: api, repository: repository, run_id: run_id, label: label, **evidence)
        @per_branch_workflows = per_branch_workflows
        @attempt = attempt
        @workflows = workflows
        @label = label
        @max_attempts = max_attempts
      end

      def call
        run = @evidence.run
        refusal = refuse_run(run) || refuse_jobs || refuse_superseded(run)
        return Result.new(false, refusal) if refusal
        # The checks above take several requests; someone may have rerun it meanwhile. GitHub refuses a rerun of
        # an active run, but nothing here can stop a newer run from being created before the next request.
        refusal = refuse_run(@evidence.run)
        return Result.new(false, refusal) if refusal
        @evidence.rerun_failed_jobs!
        Result.new(true, "No #{@label} machine was available in attempt #{@attempt}. Started attempt #{@attempt + 1} (limit #{@max_attempts}).")
      rescue TypeError, NoMethodError, KeyError
        raise Error, "Malformed GitHub API response"
      end

      private

      def refuse_run(run)
        return "This workflow is not covered by automatic retry." unless @workflows.include?(run["path"])
        return "Only push and pull request runs are retried." unless %w[push pull_request].include?(run["event"])
        return "Attempt #{@attempt} is no longer the current attempt." unless run["run_attempt"] == @attempt
        return "The run is active again." unless run["status"] == "completed"
        return "The limit of #{@max_attempts} attempts is reached. Rerun the failed jobs by hand." if @attempt >= @max_attempts
        nil
      end

      def refuse_jobs
        unfinished = @evidence.jobs(@attempt).reject { |job| %w[success skipped].include?(job["conclusion"]) }
        return "Every job succeeded or was skipped." if unfinished.empty?
        # A job skipped by `needs` is reported as skipped, so whatever is left must itself be a timeout.
        other = unfinished.find { |job| !@evidence.never_acquired?(job) }
        return nil unless other
        "Job \"#{HostedRunner.printable(other['name'])}\" ended as #{HostedRunner.printable(other['conclusion'])} for a reason other than a missing #{@label} machine."
      end

      def refuse_superseded(run)
        return "The pull request is closed or has newer commits." if run["event"] == "pull_request" && !@evidence.current_pull?(run)
        per_branch = @per_branch_workflows.include?(run["path"])
        return "A newer run of this workflow exists#{' for the same branch' if per_branch}." if @evidence.newer_run?(run, per_branch: per_branch)
        return "Another run of this workflow is waiting, and a rerun would cancel it." if run["event"] == "push" && @evidence.waiting_run?(run)
        nil
      end
    end

    # Proves that a side-effecting job never started in any earlier attempt of the current run.
    # The answer comes from GitHub's own records each time; no variable, file or output can stand in for it.
    module RerunGuard
      module_function

      def verify!(api:, repository:, run_id:, attempt:, sha:, branch:, workflow:, job_name:, label:, **evidence_options)
        raise Error, "Invalid run attempt" unless attempt.is_a?(Integer) && attempt.between?(2, MAX_RUN_ATTEMPT)
        evidence = Evidence.new(api: api, repository: repository, run_id: run_id, label: label, **evidence_options)
        run = evidence.run
        unless run["run_attempt"] == attempt && run["head_sha"] == sha && run["head_branch"] == branch &&
            run["path"] == workflow && run["event"] == "push"
          raise Error, "The workflow run does not match this job"
        end
        seen = []
        (1...attempt).each do |earlier|
          listed = evidence.jobs(earlier)
          ids = listed.map { |job| job["id"] }
          raise Error, "Attempt #{earlier} reuses a job of an earlier attempt" if (seen & ids).any?
          seen.concat(ids)
          jobs = listed.select { |job| job["name"] == job_name }
          raise Error, "Attempt #{earlier} does not have exactly one #{job_name} job" unless jobs.length == 1
          raise Error, "Attempt #{earlier} may have started #{job_name}" unless evidence.never_acquired?(jobs.first)
        end
        raise Error, "A newer run of this workflow exists" if evidence.newer_run?(run)
        true
      rescue TypeError, NoMethodError, KeyError
        raise Error, "Malformed GitHub API response"
      end
    end

    module_function

    # Job names come from the triggering branch, so they must not inject markup or workflow commands.
    def printable(value)
      value.to_s.gsub(/[^A-Za-z0-9 _.,()&-]/, "?")[0, 80]
    end

    def integer(value, name)
      raise Error, "Invalid #{name}" unless value.to_s.match?(/\A[1-9]\d{0,15}\z/)
      value.to_i
    end
  end
end
