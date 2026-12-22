#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
ruby - "${root}/.github/workflows/reusable-code-quality.yml" <<'RUBY'
require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

WORKFLOW = YAML.safe_load(File.read(ARGV.shift))
JOB = WORKFLOW.fetch("jobs").fetch("container-scan")
STEPS = JOB.fetch("steps")
REPORT = STEPS.find { |step| step["id"] == "container-results" }.fetch("run")

class ContainerScanTest < Minitest::Test
  def run_report(sarif)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "container-scan.sarif"), JSON.generate(sarif))
      env = {
        "GITHUB_OUTPUT" => File.join(dir, "output"),
        "GITHUB_STEP_SUMMARY" => File.join(dir, "summary"),
        "GITHUB_ACTOR" => "example",
        "GITHUB_SERVER_URL" => "https://github.com",
        "GITHUB_REPOSITORY" => "example/repo",
        "GITHUB_SHA" => "abcdef",
        "GITHUB_RUN_ID" => "123"
      }
      stdout, stderr, status = Open3.capture3(
        env, "bash", "-e", "-o", "pipefail", "-c", REPORT, chdir: dir
      )
      results_path = File.join(dir, "container-scan-results.json")
      summary_path = File.join(dir, "container-scan-summary.md")
      return {
        status: status,
        output: stdout + stderr,
        results: File.exist?(results_path) && File.size?(results_path) ? JSON.parse(File.read(results_path)) : nil,
        summary: File.exist?(summary_path) ? File.read(summary_path) : nil
      }
    end
  end

  def sarif(scores)
    rules = scores.each_with_index.map do |score, i|
      {
        "id" => "CVE-2026-#{1000 + i}",
        "properties" => score.nil? ? {} : { "security-severity" => score.to_s },
        "help" => { "text" => "Fix Version: 2.0\n" }
      }
    end
    results = rules.map { |rule| { "ruleId" => rule["id"], "message" => { "text" => "A vulnerability" } } }
    { "runs" => [{ "tool" => { "driver" => { "rules" => rules } }, "results" => results }] }
  end

  def test_cvss_boundaries_and_unscored_findings
    run = run_report(sarif([6.9, 7.0, 8.9, 9.0, 10.0, nil]))
    assert run[:status].success?, run[:output]
    assert_equal 2, run[:results]["high"]
    assert_equal 2, run[:results]["critical"]
    assert_equal 1, run[:results]["unscored"]
    assert_includes run[:output], "::warning::"
    assert_includes run[:summary], "2 critical, 2 high."
    assert_includes run[:summary], "1 findings have no CVSS score"
    assert_includes run[:summary], "[CVE-2026-1001](https://nvd.nist.gov/vuln/detail/CVE-2026-1001)"
    assert_includes run[:summary], "fixed in 2.0"
    assert_includes run[:summary], "https://github.com/example/repo/actions/runs/123"
    refute_includes run[:summary], "CVE-2026-1000"
  end

  def test_empty_scan_passes
    [[], nil].each do |rules|
      report = sarif([])
      report["runs"][0]["tool"]["driver"]["rules"] = rules
      run = run_report(report)
      assert run[:status].success?, run[:output]
      assert_equal 0, run[:results]["high"]
      assert_equal 0, run[:results]["critical"]
      assert_includes run[:summary], "No fixable vulnerabilities with a high or critical CVSS score"
    end
  end

  def test_invalid_sarif_fails
    run = run_report({ "runs" => [] })
    refute run[:status].success?
    assert_includes run[:output], "Invalid container scan SARIF"
    report = sarif([9.0])
    report["runs"][0]["tool"]["driver"]["rules"] = []
    run = run_report(report)
    refute run[:status].success?
    assert_includes run[:output], "Missing SARIF rule"
  end

  def test_scan_runs_without_code_security_and_enforces_findings
    assert_equal "code-security", JOB.fetch("needs")
    assert_includes JOB.fetch("if"), "!cancelled()"
    assert_includes JOB.fetch("if"), "inputs.enable_container_scan"
    scan = STEPS.find { |step| step["name"] == "Scan container image" }
    assert_equal true, scan.fetch("with").fetch("only-fixed")
    assert_equal "high", scan.fetch("with").fetch("severity-cutoff")
    upload = STEPS.find { |step| step["name"] == "Upload container SARIF" }
    assert_includes upload.fetch("if"), "needs.code-security.outputs.available == 'true'"
    enforcement = STEPS.find { |step| step["name"] == "Fail on container vulnerabilities" }
    assert_includes enforcement.fetch("if"), "!cancelled()"
    refute_includes enforcement.fetch("if"), "code-security"
  end
end
RUBY
