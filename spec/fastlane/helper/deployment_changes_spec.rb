require 'timeout'
require 'tmpdir'

describe Fastlane::Helper::DeploymentChanges do
  let(:params) { { changes: "since-last-deploy", qawolf_api_key: "qawolf_secret_key", github_token: "github_secret_token" } }
  let(:report) { { environment: "Staging", service: "ios", repository: "my-org/my-app", workspace_id: "workspace_id" } }
  let(:node_result) { exited("v24.14.1\n") }
  let(:collected) { { "outcome" => "collected", "changes" => changes, "coverage" => {} } }
  let(:sdk_result) { exited("#{collected.to_json}\n") }

  def changes
    { "items" => [{ "kind" => "commit", "title" => "Fix the login button", "sha" => "abc123" }] }
  end

  def exited(stdout, exit_code: 0, stderr: "")
    { outcome: :exited, exit_code: exit_code, stdout: stdout, stderr: stderr }
  end

  def sdk_command(*flags)
    ["npx", "--yes", "@qawolf/ci-sdk@3.13.0", "collect-changes", *flags]
  end

  def a_collect_changes_command
    start_with("npx", "--yes", "@qawolf/ci-sdk@3.13.0", "collect-changes")
  end

  def collect(params_override = {}, report_override = {})
    described_class.collect(params.merge(params_override), report.merge(report_override))
  end

  before do
    allow(described_class).to receive(:run_command) do |_env, command, _timeout|
      command.first == "node" ? node_result : sdk_result
    end
    [:message, :important, :success].each { |level| allow(Fastlane::UI).to receive(level) }
  end

  describe ".collect" do
    it "returns the collected changes" do
      expect(collect).to eq(changes)
    end

    it "runs nothing by default" do
      collect(changes: nil)
      expect(described_class).not_to have_received(:run_command)
    end

    it "runs nothing for `none`" do
      collect(changes: "none")
      expect(described_class).not_to have_received(:run_command)
    end

    it "fails on an unknown mode" do
      expect { collect(changes: "everything") }.to raise_error(FastlaneCore::Interface::FastlaneError, /`changes` must be one of none, since-last-deploy, pull-request/)
    end

    it "fails on a CI SDK version that isn't exact" do
      expect { collect(ci_sdk_version: "latest") }.to raise_error(FastlaneCore::Interface::FastlaneError, /ci_sdk_version/)
    end

    it "runs the CI SDK version given" do
      collect(ci_sdk_version: "3.14.0-beta.1")
      expect(described_class).to have_received(:run_command).with(anything, include("@qawolf/ci-sdk@3.14.0-beta.1"), anything)
    end

    it "collects since the last deploy to the report's environment and service" do
      collect
      expected = sdk_command("--environment=Staging", "--service=ios", "--repository=my-org/my-app", "--workspace-id=workspace_id")
      expect(described_class).to have_received(:run_command).with(anything, expected, 180)
    end

    it "collects the pull request without the environment or service, which the command refuses alongside it" do
      collect({ changes: "pull-request", pull_request_title: "Add dark mode", pull_request_description: "- one\n- two", pull_request_base: "origin/main" }, { pull_request_number: 42 })
      expected = sdk_command("--pull-request-number=42", "--pull-request-title=Add dark mode", "--pull-request-description=- one\n- two", "--pull-request-base=origin/main", "--repository=my-org/my-app", "--workspace-id=workspace_id")
      expect(described_class).to have_received(:run_command).with(anything, expected, 180)
    end

    it "leaves out flags with no value" do
      collect({}, { service: nil, repository: "" })
      expect(described_class).to have_received(:run_command).with(anything, sdk_command("--environment=Staging", "--workspace-id=workspace_id"), 180)
    end

    it "passes the API key, base URL and GitHub token through the environment" do
      collect(qawolf_base_url: "https://qawolf.example.com")
      expected = { "QAWOLF_API_KEY" => "qawolf_secret_key", "QAWOLF_BASE_URL" => "https://qawolf.example.com", "GITHUB_TOKEN" => "github_secret_token" }
      expect(described_class).to have_received(:run_command).with(expected, a_collect_changes_command, 180)
    end

    it "unsets the base URL when none is given, so the command reports where the plugin does" do
      collect
      expect(described_class).to have_received(:run_command).with(hash_including("QAWOLF_BASE_URL" => nil), a_collect_changes_command, 180)
    end

    it "keeps the runner's own GITHUB_TOKEN when none is given" do
      collect(github_token: nil)
      expect(described_class).to have_received(:run_command).with({ "QAWOLF_API_KEY" => "qawolf_secret_key", "QAWOLF_BASE_URL" => nil }, a_collect_changes_command, 180)
    end

    it "never passes a secret as an argument" do
      collect
      expect(described_class).not_to have_received(:run_command).with(anything, include(/secret/), anything)
    end

    [:message, :important, :success].each do |level|
      it "never logs a secret with UI.#{level}" do
        collect
        expect(Fastlane::UI).not_to have_received(level).with(/secret/)
      end
    end

    it "shows the command's log" do
      allow(described_class).to receive(:run_command).and_return(node_result, exited(collected.to_json, stderr: "Read 3 commits\n"))
      collect
      expect(Fastlane::UI).to have_received(:message).with("Read 3 commits")
    end

    context "with `pull-request` and no pull request number" do
      it "warns" do
        collect(changes: "pull-request")
        expect(Fastlane::UI).to have_received(:important).with(/needs `pull_request_number` or `merge_request_number`/)
      end

      it "runs nothing" do
        collect(changes: "pull-request")
        expect(described_class).not_to have_received(:run_command)
      end
    end

    context "when Node is missing" do
      let(:node_result) { { outcome: :not_started } }

      it "warns" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/Node.js 24.14.1 or later is needed.*isn't on the PATH/)
      end

      it "doesn't run the CI SDK" do
        collect
        expect(described_class).not_to have_received(:run_command).with(anything, a_collect_changes_command, anything)
      end
    end

    context "when Node is older than the CI SDK needs" do
      let(:node_result) { exited("v22.11.0\n") }

      it "warns with the version found" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/the runner has 22.11.0/)
      end
    end

    context "when Node is newer" do
      let(:node_result) { exited("v25.1.0\n") }

      it "collects" do
        expect(collect).to eq(changes)
      end
    end

    context "when the command times out" do
      let(:sdk_result) { { outcome: :timed_out, stderr: "#{'x' * 10_000}\nReading pull request 42\n" } }

      it "warns" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/longer than 3 minutes/)
      end

      it "shows the end of the command's log" do
        collect
        expect(Fastlane::UI).to have_received(:message).with("Reading pull request 42")
      end

      it "doesn't show more than the end of it" do
        collect
        expect(Fastlane::UI).not_to have_received(:message).with("x" * 10_000)
      end
    end

    context "when the command exits non-zero" do
      let(:sdk_result) { exited("", exit_code: 2, stderr: "--environment is given more than once.\n") }

      it "warns" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/failed \(exit code 2\)/)
      end

      it "shows why" do
        collect
        expect(Fastlane::UI).to have_received(:message).with("--environment is given more than once.")
      end
    end

    context "when the command prints something other than JSON" do
      let(:sdk_result) { exited("not json\n") }

      it "warns" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/printed no result/)
      end
    end

    context "when nothing could be collected" do
      let(:collected) { { "outcome" => "no-starting-commit", "reason" => "no-earlier-deploy", "message" => "QA Wolf has no earlier deploy." } }

      it "warns with the command's message" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/without its changes: QA Wolf has no earlier deploy./)
      end
    end

    context "when the collected changes are empty" do
      let(:collected) { { "outcome" => "collected", "changes" => { "items" => [] } } }

      it "returns no changes" do
        expect(collect).to be_nil
      end
    end

    context "when the collected changes only carry problems" do
      let(:collected) { { "outcome" => "collected", "changes" => { "items" => [], "problems" => [{ "kind" => "history-unavailable" }] } } }

      it "returns them, so QA Wolf can say what went wrong" do
        expect(collect).to eq(collected["changes"])
      end
    end

    context "when running the command raises" do
      before { allow(described_class).to receive(:run_command).and_raise(IOError) }

      it "warns" do
        collect
        expect(Fastlane::UI).to have_received(:important).with(/failed \(IOError\)/)
      end
    end
  end

  describe ".run_command" do
    before { allow(described_class).to receive(:run_command).and_call_original }

    def ruby(script)
      [RbConfig.ruby, "-e", script]
    end

    it "returns the exit code and both outputs" do
      result = described_class.run_command({}, ruby("$stdout.write('out'); $stderr.write('err'); exit 3"), 10)
      expect(result).to eq(exited("out", exit_code: 3, stderr: "err"))
    end

    it "passes the environment" do
      result = described_class.run_command({ "QAWOLF_TEST_VALUE" => "given" }, ruby("print ENV['QAWOLF_TEST_VALUE']"), 10)
      expect(result[:stdout]).to eq("given")
    end

    it "reads output larger than a pipe holds" do
      result = described_class.run_command({}, ruby("$stdout.write('x' * 1_000_000); $stderr.write('y' * 1_000_000)"), 10)
      expect([result[:stdout].length, result[:stderr].length]).to eq([1_000_000, 1_000_000])
    end

    it "stops a command that outlasts the timeout" do
      started = Time.now
      result = described_class.run_command({}, ruby("$stderr.puts('waiting'); $stderr.flush; sleep 30"), 1)
      expect([result, Time.now - started < 10]).to eq([{ outcome: :timed_out, stderr: "waiting\n" }, true])
    end

    it "keeps only the end of a large output" do
      result = described_class.run_command({}, ruby("$stdout.write('x' * 2_000_000 + 'end')"), 10)
      expect([result[:stdout].bytesize, result[:stdout].end_with?("xend")]).to eq([described_class::MAX_OUTPUT_BYTES, true])
    end

    context "with a command that starts its own child process" do
      def with_child(pid_file)
        ruby("pid = spawn(#{RbConfig.ruby.dump}, '-e', 'sleep 30'); File.write(#{pid_file.dump}, pid.to_s); Process.wait(pid)")
      end

      def child_pid(pid_file)
        Timeout.timeout(10) { sleep(0.05) until File.size?(pid_file) }
        File.read(pid_file).to_i
      end

      def stopped?(pid)
        Timeout.timeout(10) do
          loop do
            Process.kill(0, pid)
            sleep(0.05)
          end
        end
      rescue Errno::ESRCH
        true
      end

      # Interrupts the lane while the command runs, as a CI cancel does.
      def interrupt(pid_file)
        thread = Thread.new { described_class.run_command({}, with_child(pid_file), 60) }
        pid = child_pid(pid_file)
        started = Time.now
        thread.raise(Interrupt)
        raised = begin
          thread.join
          nil
        rescue Interrupt => e
          e.class
        end
        { raised: raised, child_stopped: stopped?(pid), quickly: Time.now - started < 10 }
      end

      it "stops the child process on a timeout" do
        pid_file = File.join(Dir.mktmpdir, "child.pid")
        described_class.run_command({}, with_child(pid_file), 1)
        expect(stopped?(child_pid(pid_file))).to be(true)
      end

      it "stops the child process when the lane is interrupted, and lets the interruption through" do
        expect(interrupt(File.join(Dir.mktmpdir, "child.pid"))).to eq(raised: Interrupt, child_stopped: true, quickly: true)
      end
    end

    it "reports a command that can't start" do
      expect(described_class.run_command({}, ["qawolf-command-that-does-not-exist"], 10)).to eq(outcome: :not_started)
    end
  end
end
