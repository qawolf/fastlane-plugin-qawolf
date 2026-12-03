require 'fastlane_core/configuration/config_item'
require 'fastlane_core/ui/ui'
require 'json'
require 'open3'
require_relative 'qawolf_helper'

module Fastlane
  UI = FastlaneCore::UI unless Fastlane.const_defined?(:UI)

  module Helper
    # Collects a deployment's changes with the `collect-changes` command of
    # the QA Wolf CI SDK (`@qawolf/ci-sdk` on npm), run through `npx`.
    class DeploymentChanges
      MODES = %w[none since-last-deploy pull-request]
      CI_SDK_VERSION = "3.13.0"
      MINIMUM_NODE_VERSION = "24.14.1"
      TIMEOUT_SECONDS = 3 * 60
      NODE_CHECK_TIMEOUT_SECONDS = 30
      MAX_OUTPUT_BYTES = 1024 * 1024
      LOGGED_STDERR_BYTES = 4 * 1024

      # The `changes` to add to the deployment report, or nil to report it
      # without them. Invalid options fail the lane; anything that goes wrong
      # while collecting is a warning.
      # Params :
      # +params+:: The action's options
      # +report+:: The report's validated environment, service, repository,
      #            pull request number and workspace
      def self.collect(params, report)
        mode = mode(params)
        return nil if mode == "none"

        version = ci_sdk_version(params)
        flags = flags(mode, params, report)
        return nil if flags.nil?

        return run_collect_changes(version, flags, command_env(params))
      end

      def self.mode(params)
        mode = presence(params[:changes]) || "none"
        UI.user_error!("🐺 `changes` must be one of #{MODES.join(', ')}.") unless MODES.include?(mode)

        return mode
      end

      def self.ci_sdk_version(params)
        version = presence(params[:ci_sdk_version]) || CI_SDK_VERSION
        unless version.match?(/\A\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?\z/)
          UI.user_error!("🐺 `ci_sdk_version` must be an exact version of @qawolf/ci-sdk, e.g. `#{CI_SDK_VERSION}`.")
        end

        return version
      end

      def self.presence(value)
        QawolfHelper.present?(value) ? value : nil
      end

      # The command's flags for `mode`, or nil when the mode can't run.
      def self.flags(mode, params, report)
        if mode == "pull-request"
          if report[:pull_request_number].nil?
            UI.important("🐺 `changes: \"pull-request\"` needs `pull_request_number` or `merge_request_number`, and none was given, so the deployment is reported without changes.")
            return nil
          end

          by_flag = {
            "pull-request-number" => report[:pull_request_number].to_s,
            "pull-request-title" => params[:pull_request_title],
            "pull-request-description" => params[:pull_request_description],
            "pull-request-base" => params[:pull_request_base]
          }
        else
          by_flag = { "environment" => report[:environment], "service" => report[:service] }
        end

        # `--flag=value` keeps a value that starts with a dash from reading as a flag.
        return by_flag
               .merge("repository" => report[:repository], "workspace-id" => report[:workspace_id])
               .select { |_, value| QawolfHelper.present?(value) }
               .map { |flag, value| "--#{flag}=#{value}" }
      end

      # Secrets reach the command only through its environment. A nil value
      # unsets the variable, so the command uses the same base URL as the report.
      def self.command_env(params)
        env = { "QAWOLF_API_KEY" => params[:qawolf_api_key], "QAWOLF_BASE_URL" => params[:qawolf_base_url] }
        github_token = presence(params[:github_token])
        env["GITHUB_TOKEN"] = github_token unless github_token.nil?

        return env
      end

      def self.run_collect_changes(version, flags, env)
        warning = node_warning
        unless warning.nil?
          UI.important("🐺 #{warning} The deployment is reported without its changes.")
          return nil
        end

        UI.message("🐺 Collecting the deployment's changes with @qawolf/ci-sdk@#{version}...")
        result = run_command(env, ["npx", "--yes", "@qawolf/ci-sdk@#{version}", "collect-changes"] + flags, TIMEOUT_SECONDS)

        return changes_of(result)
      rescue StandardError => e
        UI.important("🐺 Collecting the deployment's changes failed (#{e.class}), so it is reported without them.")
        return nil
      end

      # Why Node can't run the CI SDK, or nil when it can.
      def self.node_warning
        needed = "Node.js #{MINIMUM_NODE_VERSION} or later is needed to collect changes"
        result = run_command({}, ["node", "--version"], NODE_CHECK_TIMEOUT_SECONDS)
        return "#{needed}, and `node` isn't on the PATH." if result[:outcome] == :not_started

        version = result[:stdout].to_s[/\Av?(\d+\.\d+\.\d+)/, 1]
        if result[:outcome] != :exited || version.nil?
          return "#{needed}, and `node --version` didn't say which version is installed."
        end

        if Gem::Version.new(version) < Gem::Version.new(MINIMUM_NODE_VERSION)
          return "#{needed}, and the runner has #{version}. Install Node.js 24 in an earlier step."
        end

        return nil
      end

      def self.changes_of(result)
        if result[:outcome] == :timed_out
          log_stderr(tail(result[:stderr].to_s, LOGGED_STDERR_BYTES))
          UI.important("🐺 Collecting the deployment's changes took longer than #{TIMEOUT_SECONDS / 60} minutes and was stopped, so it is reported without them.")
          return nil
        end

        log_stderr(result[:stderr])

        if result[:outcome] != :exited || result[:exit_code] != 0
          UI.important("🐺 Collecting the deployment's changes failed (#{failure_of(result)}), so it is reported without them.")
          return nil
        end

        collected = parse_result(result[:stdout])
        if collected.nil?
          UI.important("🐺 Collecting the deployment's changes printed no result, so it is reported without them.")
          return nil
        end

        return changes_in(collected)
      end

      def self.log_stderr(stderr)
        stderr.to_s.each_line { |line| UI.message(line.chomp) unless line.strip.empty? }
      end

      # The last `bytes` of `text`, without a broken character at the start.
      def self.tail(text, bytes)
        return text if text.bytesize <= bytes

        return text.byteslice(-bytes, bytes).scrub("")
      end

      def self.changes_in(collected)
        if collected["outcome"] != "collected"
          UI.important("🐺 The deployment is reported without its changes: #{collected['message'] || collected['outcome']}")
          return nil
        end

        changes = collected["changes"]
        unless changes.kind_of?(Hash) && (any?(changes["items"]) || any?(changes["problems"]))
          UI.message("🐺 There are no changes to add to the deployment.")
          return nil
        end

        UI.success("🐺 Collected #{Array(changes['items']).length} change(s) to send with the deployment.")
        return changes
      end

      def self.failure_of(result)
        return "the command could not start" if result[:outcome] == :not_started
        return "the command was stopped" if result[:exit_code].nil?

        return "exit code #{result[:exit_code]}"
      end

      # The command prints its result as JSON on the last line of stdout.
      def self.parse_result(stdout)
        line = stdout.to_s.lines.map(&:strip).reject(&:empty?).last
        return nil if line.nil?

        parsed = JSON.parse(line)
        return parsed.kind_of?(Hash) ? parsed : nil
      rescue JSON::ParserError
        return nil
      end

      def self.any?(value)
        value.kind_of?(Array) && !value.empty?
      end

      # Runs `command` without a shell, so nothing is echoed to the log, and
      # stops it with its child processes after `timeout_seconds`, or when the
      # lane is interrupted. Answers `{ outcome: :exited, exit_code:, stdout:,
      # stderr: }`, `{ outcome: :timed_out, stderr: }` or `{ outcome:
      # :not_started }`. Each output keeps its last MAX_OUTPUT_BYTES.
      def self.run_command(env, command, timeout_seconds)
        spawn_options = Gem.win_platform? ? {} : { pgroup: true }
        Open3.popen3(env, *command, spawn_options) do |stdin, stdout, stderr, wait_thread|
          stdin.close
          stdout_reader = reader(stdout)
          stderr_reader = reader(stderr)

          if wait_thread.join(timeout_seconds).nil?
            stop(wait_thread)
            return { outcome: :timed_out, stderr: output_of(stderr_reader) }
          end

          return {
            outcome: :exited,
            exit_code: wait_thread.value.exitstatus,
            stdout: output_of(stdout_reader),
            stderr: output_of(stderr_reader)
          }
        ensure
          # A signal such as a CI cancel reaches the plugin, not the command's group.
          stop(wait_thread) if wait_thread.alive?
        end
      rescue SystemCallError
        return { outcome: :not_started }
      end

      # Both pipes are drained while the command runs, so a large output can't block it.
      def self.reader(io)
        Thread.new do
          Thread.current.report_on_exception = false
          kept = String.new(encoding: Encoding::BINARY)
          loop do
            kept << io.readpartial(64 * 1024)
            kept = kept.byteslice(-MAX_OUTPUT_BYTES, MAX_OUTPUT_BYTES) if kept.bytesize > MAX_OUTPUT_BYTES
          end
        rescue IOError
          kept.force_encoding(Encoding::UTF_8).scrub("")
        end
      end

      # A child process that outlives the command can hold a pipe open, so the
      # wait for the rest of its output is bounded.
      def self.output_of(reader)
        reader.join(10).nil? ? "" : reader.value.to_s
      end

      def self.stop(wait_thread)
        target = Gem.win_platform? ? wait_thread.pid : -wait_thread.pid
        ["TERM", "KILL"].find do |signal|
          Process.kill(signal, target)
          !wait_thread.join(5).nil?
        rescue SystemCallError
          true
        end
      end

      def self.available_options
        [
          FastlaneCore::ConfigItem.new(key: :changes,
                                       description: "Which changes to send, collected by the QA Wolf CI SDK: `none`, `since-last-deploy` (the commits since the last deployment QA Wolf saw to `environment`, from the local git history) or `pull-request` (the pull request `pull_request_number` names). Needs Node.js #{MINIMUM_NODE_VERSION} or later. Defaults to `none`",
                                       optional: true,
                                       default_value: "none",
                                       type: String),
          FastlaneCore::ConfigItem.new(key: :github_token,
                                       env_name: "GITHUB_TOKEN",
                                       description: "With `changes`, a GitHub token that can read the repository's pull requests, to send their titles, descriptions and changed files. Only sent to GitHub, never to QA Wolf",
                                       optional: true,
                                       sensitive: true,
                                       type: String),
          FastlaneCore::ConfigItem.new(key: :pull_request_title,
                                       description: "With `changes: \"pull-request\"`, the pull request's title, for when it can't be read from GitHub",
                                       optional: true,
                                       type: String),
          FastlaneCore::ConfigItem.new(key: :pull_request_description,
                                       description: "With `changes: \"pull-request\"`, the pull request's description",
                                       optional: true,
                                       type: String),
          FastlaneCore::ConfigItem.new(key: :pull_request_base,
                                       description: "With `changes: \"pull-request\"`, the commit or branch the pull request merges into, e.g. `origin/main`, to read its changed files from the local git history",
                                       optional: true,
                                       type: String),
          FastlaneCore::ConfigItem.new(key: :ci_sdk_version,
                                       description: "The exact version of @qawolf/ci-sdk that `changes` runs. Defaults to the version this plugin release was tested with",
                                       optional: true,
                                       default_value: CI_SDK_VERSION,
                                       type: String)
        ]
      end
    end
  end
end
