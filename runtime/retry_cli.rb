# frozen_string_literal: true
require_relative "hosted_runner"

# Entry point of actions/retry-unacquired. A refusal is a normal result; an unreadable answer fails the job
# so that a run left without a retry is visible.
summary = lambda do |title, reason|
  text = "### #{title}\n\n#{reason}\n"
  File.write(ENV["GITHUB_STEP_SUMMARY"], text, mode: "a") unless ENV["GITHUB_STEP_SUMMARY"].to_s.empty?
  puts "#{title}: #{reason}"
end
begin
  hosted = SharedCI::HostedRunner
  run_id = hosted.integer(ENV["RETRY_RUN_ID"], "run id")
  result = hosted::Retry.new(
    api: hosted::Api.new(token: ENV["RETRY_GITHUB_TOKEN"]), repository: ENV["GITHUB_REPOSITORY"], run_id: run_id,
    attempt: hosted.integer(ENV["RETRY_RUN_ATTEMPT"], "run attempt"), workflows: ENV["RETRY_WORKFLOWS"].to_s.split,
    per_branch_workflows: ENV["RETRY_PER_BRANCH_WORKFLOWS"].to_s.split, label: ENV["RETRY_RUNNER_LABEL"], max_attempts: hosted.integer(ENV["RETRY_MAX_ATTEMPTS"], "attempt limit")
  ).call
  summary.call(result.rerun ? "Retried run #{run_id}" : "Did not retry run #{run_id}", result.reason)
rescue SharedCI::HostedRunner::Error => error
  summary.call("Did not retry", "Could not decide safely. #{error.message}")
  puts "::error::Automatic retry could not decide safely; see the job summary"
  exit 1
end
