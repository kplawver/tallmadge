# frozen_string_literal: true

module Tallmadge
  # One-way mirror of the irreplaceable part of ~/.tallmadge (state, user
  # content, plugins that exist nowhere else) into a backup directory: a
  # folder in a dotfiles repo or inside a cloud client's local mount. When
  # the directory sits in a git work tree every change is committed and
  # pushed. Re-fetchable plugin copies, marketplace clones, the cache, and
  # local undo backups are never mirrored; restore reinstalls plugins from
  # their recorded sources.
  module Backup
    FORMAT_VERSION = 1
    REDACTED = "<clpr:redacted>"
    # "${TOKEN}" / "$TOKEN" are references, kept verbatim.
    ENV_REF = /\A\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\z/
    SECRET_KEYS = %w[env headers].freeze
    LOCAL_SOURCE_TYPES = %w[user path].freeze
    # Mirrored subtrees that are pruned to match the source.
    PRUNED_ROOTS = %w[profiles store].freeze
    Result = Struct.new(:changed, :warnings)

    module_function

    # ---- config (machine-local, never mirrored) ------------------------------

    def config
      path = Paths.backup_config_file
      return nil unless File.exist?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError => e
      raise Error, "backup config #{path} is corrupt: #{e.message}"
    end

    def write_config(hash)
      File.write(Paths.backup_config_file, JSON.pretty_generate(hash) + "\n")
    end

    # ---- portable state and redaction ----------------------------------------

    # state.json without machine-local detail: harness link paths, and the
    # flags describing files in this machine's ~/.agents. Harness ids are
    # kept so a restore relinks them.
    def portable_state(data)
      copy = State.deep_dup(data)
      copy["profiles"].each_value do |prof|
        prof["harnesses"] = (prof["harnesses"] || {}).transform_values do |entry|
          { "linkedAt" => entry["linkedAt"], "links" => {} }
        end
        prof["composed"] = { "agentsMd" => false, "mcpJson" => false }
        prof["mcpOrigins"] = {}
      end
      copy
    end

    def mcp_file?(rel, state_data)
      File.fnmatch?("profiles/*/mcp.json", rel, File::FNM_PATHNAME) ||
        rel.match?(%r{\Astore/[^/]+/\.?mcp\.json\z}) ||
        state_data["profiles"].any? { |_, prof| prof.dig("userContent", "mcpJson") == rel }
    end

    # Yields (server name, "env"|"headers", values Hash) for every secret
    # bearing map in a parsed mcp.json.
    def each_secret_map(data)
      servers = data.is_a?(Hash) ? data["mcpServers"] : nil
      return unless servers.is_a?(Hash)

      servers.each do |server, cfg|
        next unless cfg.is_a?(Hash)

        SECRET_KEYS.each { |key| yield server, key, cfg[key] if cfg[key].is_a?(Hash) }
      end
    end

    # mcp.json text with literal env/headers values replaced; nil when the
    # text cannot be parsed, so the caller never mirrors it unredacted.
    def redact_mcp(text)
      data = JSON.parse(text)
      return nil unless data.is_a?(Hash)

      each_secret_map(data) do |_, _, values|
        values.each { |name, value| values[name] = REDACTED if value.is_a?(String) && !value.match?(ENV_REF) }
      end
      JSON.pretty_generate(data) + "\n"
    rescue JSON::ParserError
      nil
    end

    # Fills redacted values from this machine's copy of the same file.
    # Returns [json, unresolved] with unresolved as "<server>.<key>.<NAME>".
    def unredact_mcp(text, local_text)
      data = JSON.parse(text)
      local = begin
        local_text && JSON.parse(local_text)
      rescue JSON::ParserError
        nil
      end
      known = {}
      each_secret_map(local) { |server, key, values| known[[server, key]] = values }

      unresolved = []
      each_secret_map(data) do |server, key, values|
        values.each do |name, value|
          next unless value == REDACTED

          mine = known.dig([server, key], name)
          if mine.is_a?(String) && mine != REDACTED
            values[name] = mine
          else
            unresolved << "#{server}.#{key}.#{name}"
          end
        end
      end
      [JSON.pretty_generate(data) + "\n", unresolved]
    rescue JSON::ParserError
      [text, []]
    end

    # ---- mirror --------------------------------------------------------------

    # {"<prefix>/<rel>" => abs} for every regular file under base. Symlinked
    # files are followed; symlinked directories are reported, not descended.
    def files_under(base, prefix, warnings)
      Dir.glob("**/*", File::FNM_DOTMATCH, base: base).sort.each_with_object({}) do |rel, found|
        next if Paths::IGNORED_ENTRIES.include?(File.basename(rel))

        abs = File.join(base, rel)
        if File.symlink?(abs) && File.directory?(abs)
          warnings << "skipped symlinked directory #{prefix}/#{rel}"
        elsif File.file?(abs)
          found["#{prefix}/#{rel}"] = abs
        end
      end
    end

    # Profile userContent paths that live outside profiles/ (legacy
    # locations such as store/user/agents.md).
    def loose_user_content(state_data)
      state_data["profiles"].each_value.flat_map do |prof|
        (prof["userContent"] || {}).values.compact.reject { |rel| rel.start_with?("profiles/") }
      end.uniq
    end

    # Returns [{rel => [:text, String] | [:file, abs]}, warnings]: the exact
    # content of a backup directory for this state.
    def entries(state, redact:)
      warnings = []
      files = files_under(Paths.profiles_dir, "profiles", warnings)
      loose_user_content(state.data).each do |rel|
        abs = File.join(Paths.tallmadge_home, rel)
        files[rel] = abs if File.file?(abs)
      end
      state.plugins.each do |id, entry|
        next unless LOCAL_SOURCE_TYPES.include?(entry.dig("source", "type"))

        files.merge!(files_under(Paths.plugin_dir(id), "store/#{id}", warnings))
      end

      wanted = {
        "manifest.json" => [:text, JSON.pretty_generate("formatVersion" => FORMAT_VERSION) + "\n"],
        "state.json" => [:text, JSON.pretty_generate(portable_state(state.data)) + "\n"]
      }
      files.each do |rel, abs|
        unless redact && mcp_file?(rel, state.data)
          wanted[rel] = [:file, abs]
          next
        end

        text = redact_mcp(File.read(abs))
        if text
          wanted[rel] = [:text, text]
        else
          warnings << "skipped #{rel}: not valid JSON, cannot redact"
        end
      end
      [wanted, warnings]
    end

    # Brings dest in line with the current state. Content alone decides
    # "changed": cloud mounts may not keep mode bits. Only files under
    # dest/profiles and dest/store are ever deleted.
    def mirror(dest, redact: true)
      wanted, warnings = entries(State.load, redact: redact)
      changed = []

      wanted.each do |rel, (kind, value)|
        target = File.join(dest, rel)
        if kind == :text
          next if File.file?(target) && File.read(target) == value

          FileUtils.mkdir_p(File.dirname(target))
          File.write(target, value)
        else
          next if File.file?(target) && FileUtils.identical?(value, target)

          FileUtils.mkdir_p(File.dirname(target))
          FileUtils.cp(value, target)
          File.chmod(File.stat(value).mode & 0o777, target)
        end
        changed << rel
      end

      PRUNED_ROOTS.each do |root|
        base = File.join(dest, root)
        files_under(base, root, []).each do |rel, abs|
          next if wanted.key?(rel)

          File.delete(abs)
          changed << rel
        end
        dirs = Dir.glob("**/*", File::FNM_DOTMATCH, base: base).map { |rel| File.join(base, rel) }
        dirs.select! { |path| File.basename(path) != "." && File.directory?(path) && !File.symlink?(path) }
        dirs.sort_by { |path| -path.length }.each { |path| Dir.rmdir(path) if Dir.empty?(path) }
      end

      Result.new(changed, warnings)
    end

    # ---- commands ------------------------------------------------------------

    def now(quiet: false)
      cfg = config or raise Error, "backup is not configured (run: clpr backup init DIR)"
      dir = cfg["dir"]
      # Never created here: an unmounted drive must not produce a stray folder.
      raise Error, "backup directory #{dir} is missing" unless Dir.exist?(dir)

      result = mirror(dir)
      sha, pushed, git_warnings = commit_and_push(dir, cfg)

      if result.changed.any?
        count = result.changed.size
        suffix = sha ? " (commit #{sha[0, 7]}#{pushed ? ', pushed' : ''})" : ""
        Reporter.ok "backed up #{count} file#{count == 1 ? '' : 's'} to #{dir}#{suffix}"
      elsif !quiet
        Reporter.info "backup up to date (#{dir})"
      end
      git_warnings.each { |msg| Reporter.warn msg }
      result.warnings.each { |msg| Reporter.warn msg } unless quiet
      result
    end

    # Returns [sha or nil, pushed, warnings].
    def commit_and_push(dir, cfg)
      top = Git.toplevel(dir)
      return [nil, false, []] unless top
      if Git.busy?(top)
        return [nil, false, ["#{top} is mid-merge/rebase or detached; files written, not committed"]]
      end

      sha = Git.commit_path(top, File.realpath(dir), "clpr backup #{Time.now.utc.iso8601}")
      return [nil, false, []] unless sha || cfg["pushPending"]

      begin
        Git.push(top)
      rescue Error => e
        unless cfg["pushPending"]
          cfg["pushPending"] = true
          write_config(cfg)
        end
        return [sha, false, ["committed but not pushed: #{e.message.lines.first&.strip}"]]
      end
      write_config(cfg) if cfg.delete("pushPending")
      [sha, true, []]
    end

    # Runs after every clpr command. Never raises, never changes the exit code.
    def auto
      return unless File.exist?(Paths.backup_config_file) && File.exist?(Paths.state_file)

      now(quiet: true)
    rescue Error, SystemCallError => e
      Reporter.warn "backup failed: #{e.message.lines.first&.strip}"
    end

    def init(dir, chezmoi: false, force: false)
      raise Error, "pass a directory or --chezmoi" if dir.nil? == !chezmoi

      if chezmoi
        begin
          dir = File.join(Git.run("chezmoi", "source-path").strip, ".tallmadge-backup")
        rescue Errno::ENOENT
          raise Error, "chezmoi not found on PATH"
        end
      end
      dir = File.expand_path(dir)

      home = real_existing(Paths.tallmadge_home)
      real = real_existing(dir)
      if real == home || real.start_with?(home + "/")
        raise Error, "backup directory cannot be inside #{Paths.tallmadge_home}"
      end

      if File.exist?(File.join(dir, "manifest.json"))
        unless force
          raise Error, "#{dir} already holds a clpr backup — restore it with " \
                       "`clpr backup restore --from #{dir}`, or pass --force to overwrite it " \
                       "with this machine's state"
        end
      elsif Dir.exist?(dir) && (Dir.children(dir) - Paths::IGNORED_ENTRIES).any?
        raise Error, "#{dir} is not empty and is not a clpr backup"
      end

      FileUtils.mkdir_p(dir)
      Paths.ensure_skeleton!
      write_config("dir" => dir)

      top = Git.toplevel(dir)
      Reporter.ok "backups go to #{dir}"
      Reporter.info(top ? "git repository #{top}: every change is committed and pushed"
                        : "plain directory: files are written, nothing is committed")
      Reporter.info "values under env/headers in mcp.json files are stored as #{REDACTED}; " \
                    "${VAR} references are kept"

      State.load.save unless File.exist?(Paths.state_file)
      now
    end

    # path with its deepest existing ancestor resolved through symlinks.
    def real_existing(path)
      rest = []
      until File.exist?(path)
        rest.unshift(File.basename(path))
        path = File.dirname(path)
      end
      File.join(File.realpath(path), *rest)
    end

    def status
      cfg = config
      unless cfg
        Reporter.info "backup not configured (clpr backup init DIR)"
        return
      end

      Reporter.info "backup directory: #{cfg['dir']}"
      Reporter.info "git: #{Git.toplevel(cfg['dir']) || 'no'}"
      Reporter.info "push pending" if cfg["pushPending"]
    end

    def disable
      cfg = config
      unless cfg
        Reporter.info "backup not configured"
        return
      end

      File.delete(Paths.backup_config_file)
      Reporter.ok "backup disabled (#{cfg['dir']} left in place)"
    end

    # ---- restore -------------------------------------------------------------

    # Rebuilds ~/.tallmadge and ~/.agents from a backup directory. Plugins
    # with a remote source are reinstalled at that source's current head.
    def restore(from: nil, yes: false)
      dir = File.expand_path(from || config&.dig("dir") || raise(Error, "no backup directory: pass --from DIR"))
      wanted = read_backup!(dir)
      snapshot = snapshot_current!(dir, yes)

      # Marketplace.add_git moves a clone onto marketplaces/<name>, so the
      # old trees must be gone, not merely overwritten.
      [Paths.store_dir, Paths.marketplaces_dir, Paths.profiles_dir].each { |path| FileUtils.rm_rf(path) }
      Paths.ensure_skeleton!

      unresolved = []
      user_files = files_under(File.join(dir, "profiles"), "profiles", [])
      loose_user_content(wanted).each do |rel|
        src = File.join(dir, rel)
        user_files[rel] = src if File.file?(src)
      end
      user_files.each do |rel, src|
        restore_file(src, rel, mcp_file?(rel, wanted), snapshot, unresolved)
      end

      # With no plugins recorded every install below is a first install:
      # nothing is deactivated, and the profiles' active flags survive.
      data = State.deep_dup(wanted)
      data["plugins"] = {}
      data["marketplaces"] = {}
      state = State.new(data).save

      restore_marketplaces(state, wanted)
      failed = restore_plugins(state, wanted, dir, snapshot, unresolved)

      # Installs register themselves with the active profile, and a profile
      # entry without a store dir would be linked as a dangling symlink.
      state.profiles.each do |name, prof|
        keep = wanted.dig("profiles", name, "plugins") || {}
        prof["plugins"].select! { |id, _| keep.key?(id) && !failed.key?(id) }
      end
      failed.each { |id, msg| Reporter.err "#{id}: not restored (#{msg})" }

      Activator.new(state).apply_profile!
      write_config("dir" => dir)

      Reporter.ok "restored #{state.plugins.size} plugin(s) and #{state.marketplaces.size} marketplace(s) from #{dir}"
      Reporter.info "previous state saved to #{snapshot}" if snapshot
      if unresolved.any?
        Reporter.warn "refill redacted values (clpr edit mcp.json): #{unresolved.join(', ')}"
      end
      raise Error, "#{failed.size} plugin(s) could not be restored" if failed.any?
    end

    # Parsed state.json of the backup at dir.
    def read_backup!(dir)
      manifest = JSON.parse(File.read(File.join(dir, "manifest.json")))
      version = manifest.is_a?(Hash) ? manifest["formatVersion"] : nil
      raise Error, "#{dir} is not a clpr backup" unless version.is_a?(Integer)
      raise Error, "backup format #{version} is newer than this clpr supports" if version > FORMAT_VERSION

      wanted = JSON.parse(File.read(File.join(dir, "state.json")))
      raise Error, "#{dir} is not a clpr backup" unless wanted.is_a?(Hash) && wanted["version"] == 2

      wanted
    rescue SystemCallError, JSON::ParserError
      raise Error, "#{dir} is not a clpr backup"
    end

    # Confirms, saves an unredacted copy of this machine's data under
    # backups/, and removes its links from ~/.agents. Returns the copy's
    # path, or nil when there is no state to replace.
    def snapshot_current!(dir, yes)
      return nil unless File.exist?(Paths.state_file)

      unless yes
        $stdout.print "Replace this machine's clpr state with the backup at #{dir}? [y/N] "
        raise Error, "aborted; nothing was changed" unless $stdin.gets.to_s.strip.downcase.start_with?("y")
      end

      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%SZ")
      snapshot = File.join(Paths.backups_dir, "#{stamp}-pre-restore")
      mirror(snapshot, redact: false)
      Activator.new(State.load).teardown_profile!
      snapshot
    end

    # Copies one backup file to its place under ~/.tallmadge; mcp files get
    # their redacted values back from the pre-restore snapshot when it has them.
    def restore_file(src, rel, mcp, snapshot, unresolved)
      dest = File.join(Paths.tallmadge_home, rel)
      FileUtils.mkdir_p(File.dirname(dest))
      return FileUtils.cp(src, dest) unless mcp

      local = snapshot && File.join(snapshot, rel)
      text, missing = unredact_mcp(File.read(src), local && File.file?(local) ? File.read(local) : nil)
      File.write(dest, text)
      unresolved.concat(missing.map { |entry| "#{rel} #{entry}" })
    end

    def restore_marketplaces(state, wanted)
      wanted["marketplaces"].each do |name, entry|
        source = entry["source"] || {}
        spec = case source["type"]
               when "github" then source["repo"]
               when "git", "url" then source["url"]
               when "path" then source["path"]
               end
        raise Error, "unknown source type #{source['type'].inspect}" unless spec

        Marketplace.add(state, spec, auto_install: false)
      rescue Error => e
        Reporter.warn "marketplace #{name} not restored (#{e.message.lines.first&.strip})"
      end

      # Marketplace.add registers with the active profile only.
      state.profiles.each do |name, prof|
        prof["marketplaces"] = (wanted.dig("profiles", name, "marketplaces") || []) & state.marketplaces.keys
      end
    end

    # Returns {id => reason} for plugins that could not be restored.
    def restore_plugins(state, wanted, dir, snapshot, unresolved)
      installer = Installer.new(state)
      failed = {}
      wanted["plugins"].each do |id, entry|
        source = entry["source"] || {}
        if LOCAL_SOURCE_TYPES.include?(source["type"])
          src = File.join(dir, "store", id)
          raise Error, "no copy in backup" unless Dir.exist?(src)

          Store.copy_into(src, Paths.plugin_dir(id))
          %w[mcp.json .mcp.json].each do |name|
            file = File.join(src, name)
            restore_file(file, "store/#{id}/#{name}", true, snapshot, unresolved) if File.file?(file)
          end
          installer.finish(id, source, nil, report: false)
        else
          installer.reinstall(id, source) or raise Error, "unknown source type #{source['type'].inspect}"
        end
      rescue Error => e
        FileUtils.rm_rf(Paths.plugin_dir(id))
        failed[id] = e.message.lines.first&.strip
      end
      failed
    end
  end

  # Thor subcommand: clpr backup ...
  class BackupCLI < Thor
    class_option :no_color, type: :boolean, default: false

    default_task :now

    desc "init [DIR]", "Back up to DIR (a dotfiles repo or synced folder) after every successful command"
    option :chezmoi, type: :boolean, desc: "Use .tallmadge-backup inside the chezmoi source directory"
    option :force, type: :boolean, desc: "Overwrite a backup already in DIR with this machine's state"
    def init(dir = nil)
      Backup.init(dir, chezmoi: options[:chezmoi], force: options[:force])
    end

    desc "now", "Back up now (the default subcommand)"
    def now
      Backup.now
    end

    desc "status", "Show where backups go"
    def status
      Backup.status
    end

    desc "disable", "Stop backing up (the backup directory is left in place)"
    def disable
      Backup.disable
    end

    desc "restore", "Rebuild this machine's clpr state from a backup, reinstalling plugins from their sources"
    option :from, desc: "Backup directory (default: the configured one)"
    option :yes, aliases: "-y", type: :boolean, desc: "Replace existing state without asking"
    def restore
      Backup.restore(from: options[:from], yes: options[:yes])
    end
  end
end
