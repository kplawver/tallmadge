# frozen_string_literal: true

module Tallmadge
  # Thin wrapper around the git binary. Every failure raises Tallmadge::Error
  # with the command and captured output.
  module Git
    module_function

    def clone(url, dir, ref: nil)
      if ref && ref.match?(/\A[0-9a-f]{40}\z/)
        # --branch cannot address a sha; clone and detach.
        run("git", "clone", url, dir)
        run("git", "-C", dir, "checkout", "--detach", ref)
      else
        args = ["git", "clone", "--depth", "1"]
        args += ["--branch", ref] if ref
        run(*args, url, dir)
      end
      dir
    end

    def head_sha(dir)
      run("git", "-C", dir, "rev-parse", "HEAD").strip
    end

    # First column of the first ls-remote line. ref nil -> HEAD.
    def ls_remote_sha(url, ref = nil)
      out = run("git", "ls-remote", url, ref || "HEAD")
      first = out.lines.first
      if first.nil? || first.strip.empty?
        raise Error, "git ls-remote #{url} returned no refs"
      end

      first.split(/\s+/).first
    end

    def pull(dir)
      run("git", "-C", dir, "pull", "--ff-only")
    end

    # Work-tree root containing dir, or nil when dir is not in one.
    def toplevel(dir)
      run("git", "-C", dir, "rev-parse", "--show-toplevel").strip
    rescue Error, Errno::ENOENT
      nil
    end

    # True when committing to top would land on a detached HEAD or in the
    # middle of a merge, cherry-pick, or rebase.
    def busy?(top)
      begin
        run("git", "-C", top, "symbolic-ref", "-q", "HEAD")
      rescue Error
        return true
      end
      git_dir = run("git", "-C", top, "rev-parse", "--absolute-git-dir").strip
      %w[MERGE_HEAD CHERRY_PICK_HEAD rebase-merge rebase-apply].any? do |marker|
        File.exist?(File.join(git_dir, marker))
      end
    end

    # Commits every change under path and nothing else; whatever else is
    # staged stays staged. Returns the new sha, or nil when path is clean.
    def commit_path(top, path, message)
      run("git", "-C", top, "add", "-A", "--", path)
      return nil if run("git", "-C", top, "status", "--porcelain", "--", path).empty?

      run("git", "-C", top, "commit", "-q", "-m", message, "--", path)
      head_sha(top)
    end

    def push(top)
      run("git", "-C", top, "push", env: { "GIT_TERMINAL_PROMPT" => "0" })
    end

    def run(*cmd, env: {})
      out, err, status = Open3.capture3(env, *cmd)
      unless status.success?
        detail = err.strip.empty? ? out.strip : err.strip
        raise Error, "command failed: #{cmd.join(' ')}\n#{detail}"
      end

      out
    end
  end
end
