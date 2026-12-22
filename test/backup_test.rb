# frozen_string_literal: true

require_relative "test_helper"

class BackupTest < Minitest::Test
  include TallmadgeTestHelpers

  Backup = Tallmadge::Backup

  # The sandbox HOME has no global gitconfig, so identity is passed inline.
  def git(dir, *args)
    ok = system("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", *args,
                out: File::NULL, err: File::NULL)
    assert ok, "git #{args.join(' ')} failed in #{dir}"
  end

  def git_out(dir, *args)
    out, status = Open3.capture2("git", "-C", dir, *args)
    assert status.success?, "git #{args.join(' ')} failed in #{dir}"
    out
  end

  def install_path_plugin(id: "demo", skill: "hello")
    dir = home("fixture", id)
    write File.join(dir, "skills", skill, "SKILL.md"), skill_md(name: skill)
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: id) }
    dir
  end

  # A git repo holding one skill, installed through its file:// URL.
  def install_git_plugin(id: "gitplug", skill: "gskill")
    dir = home("gitfix", id)
    write File.join(dir, "skills", skill, "SKILL.md"), skill_md(name: skill)
    FileUtils.mkdir_p(dir)
    git(dir, "init")
    git(dir, "add", "-A")
    git(dir, "commit", "-m", "init")
    capture_io { Tallmadge::Installer.new(state).install_git("file://#{dir}") }
    dir
  end

  def activate_skill(id, skill)
    capture_io { Tallmadge::Activator.new(state).activate(id, only: [["skills", skill]]) }
  end

  def add_secret_mcp
    capture_io do
      Tallmadge::Mcp.add(state, "gh", %w[npx x], env: ["TOKEN=abc", "REF=${HOME_TOKEN}"])
      Tallmadge::Mcp.add(state, "hdr", [],
                         config: '{"type":"http","url":"https://example.com","headers":{"X-Key":"v"}}')
    end
  end

  def profile_mcp
    JSON.parse(File.read(home(".tallmadge", "profiles", "default", "mcp.json")))["mcpServers"]
  end

  def backup_config
    JSON.parse(File.read(Tallmadge::Paths.backup_config_file))
  end

  # A clone of a local bare repo with one pushed commit; returns
  # [clone, bare, backup dir inside the clone].
  def dotfiles_clone
    bare = home("remote.git")
    clone = home("dotfiles")
    FileUtils.mkdir_p(bare)
    git(bare, "init", "--bare")
    git(@sandbox, "clone", bare, clone)
    git(clone, "config", "user.name", "t")
    git(clone, "config", "user.email", "t@example.com")
    write File.join(clone, "README.md"), "dotfiles\n"
    git(clone, "add", "-A")
    git(clone, "commit", "-m", "init")
    git(clone, "push", "-u", "origin", "HEAD")
    [clone, bare, File.join(clone, ".tallmadge-backup")]
  end

  # State exercising every restorable kind: an active path-plugin skill, an
  # active git-plugin skill, a user skill, a second profile with its own
  # selection, and an mcp server holding a secret. Returns the backup dir.
  def build_full_state
    fixture = install_path_plugin
    @git_fixture = install_git_plugin
    activate_skill("demo", "hello")
    activate_skill("gitplug", "gskill")
    capture_io do
      Tallmadge::Skills.create_user_skill!(state, "mine")
      Tallmadge::Profiles.create(state, "work")
      Tallmadge::Profiles.switch(state, "work")
    end
    activate_skill("demo", "hello")
    capture_io { Tallmadge::Profiles.switch(state, "default") }
    add_secret_mcp
    # The path plugin must come back from the backup, not from its origin.
    FileUtils.rm_rf(fixture)

    dir = home("bk")
    capture_io { Backup.init(dir) }
    dir
  end

  def wipe_machine
    FileUtils.rm_rf(home(".tallmadge"))
    FileUtils.rm_rf(home(".agents"))
  end

  def assert_store_link(*parts)
    link = agents(*parts)
    assert File.symlink?(link), "#{link} is not a symlink"
    assert File.realpath(link).start_with?(File.realpath(store) + "/"), "#{link} does not resolve into the store"
  end

  # 1. Only data that exists nowhere else is mirrored.
  def test_mirror_copies_only_the_irreplaceable_subset
    install_path_plugin
    install_git_plugin
    capture_io { Tallmadge::Skills.create_user_skill!(state, "mine") }
    write home(".tallmadge", "profiles", "default", "agents.md"), "Mine.\n"
    write home(".tallmadge", "cache", "hub.json"), "{}"
    write home(".tallmadge", "backups", "old", "x"), "x"

    dest = home("bk")
    Backup.mirror(dest)

    assert File.file?(File.join(dest, "state.json"))
    assert_equal "Mine.\n", File.read(File.join(dest, "profiles", "default", "agents.md"))
    assert File.file?(File.join(dest, "store", "demo", "skills", "hello", "SKILL.md"))
    assert File.file?(File.join(dest, "store", "user-skills", "skills", "mine", "SKILL.md"))
    refute File.exist?(File.join(dest, "store", "gitplug"))
    %w[marketplaces cache backups].each { |name| refute File.exist?(File.join(dest, name)), name }
  end

  # 2. Machine-local paths and flags never reach the mirror.
  def test_mirrored_state_drops_machine_local_detail
    s = state
    s.harnesses["claude"] = { "linkedAt" => "t", "links" => { "/a" => "/b" } }
    s.composed["mcpJson"] = true
    s.mcp_origins["gh"] = "user"
    s.save

    dest = home("bk")
    Backup.mirror(dest)

    prof = JSON.parse(File.read(File.join(dest, "state.json")))["profiles"]["default"]
    assert_equal({ "linkedAt" => "t", "links" => {} }, prof["harnesses"]["claude"])
    assert_equal({ "agentsMd" => false, "mcpJson" => false }, prof["composed"])
    assert_equal({}, prof["mcpOrigins"])
    assert_equal({ "/a" => "/b" }, state.harnesses["claude"]["links"], "live state must be untouched")
  end

  # 3. Literal env/header values are redacted; ${VAR} references are kept.
  def test_mirror_redacts_mcp_secrets
    add_secret_mcp
    dest = home("bk")
    Backup.mirror(dest)

    mirrored = JSON.parse(File.read(File.join(dest, "profiles", "default", "mcp.json")))["mcpServers"]
    assert_equal "<clpr:redacted>", mirrored["gh"]["env"]["TOKEN"]
    assert_equal "${HOME_TOKEN}", mirrored["gh"]["env"]["REF"]
    assert_equal "<clpr:redacted>", mirrored["hdr"]["headers"]["X-Key"]
    assert_equal %w[x], mirrored["gh"]["args"]
    assert_equal "abc", profile_mcp["gh"]["env"]["TOKEN"]
  end

  def test_unparseable_mcp_file_is_skipped_not_leaked
    write home(".tallmadge", "profiles", "default", "mcp.json"), '{"mcpServers": {"gh": {"env": {"TOKEN": "abc"'
    dest = home("bk")
    result = Backup.mirror(dest)

    refute File.exist?(File.join(dest, "profiles", "default", "mcp.json"))
    assert_match(/skipped profiles\/default\/mcp\.json/, result.warnings.join("\n"))
  end

  # 4. A second run changes nothing; deletions propagate; strangers survive.
  def test_mirror_is_idempotent_and_prunes_deleted_files
    capture_io { Tallmadge::Skills.create_user_skill!(state, "mine") }
    dest = home("bk")
    Backup.mirror(dest)
    write File.join(dest, "README.md"), "notes\n"

    assert_equal [], Backup.mirror(dest).changed

    capture_io { Tallmadge::Skills.delete_user_skill!(state, "mine") }
    result = Backup.mirror(dest)

    rel = "store/user-skills/skills/mine/SKILL.md"
    assert_includes result.changed, rel
    refute File.exist?(File.join(dest, "store", "user-skills", "skills", "mine"))
    assert File.file?(File.join(dest, "README.md"))
  end

  # 5. In a git work tree the backup is committed alone and pushed.
  def test_git_backup_commits_only_its_own_paths_and_pushes
    install_path_plugin
    clone, bare, dir = dotfiles_clone
    write File.join(clone, "unrelated.txt"), "wip\n"
    git(clone, "add", "unrelated.txt")

    out, = capture_io { Backup.init(dir) }

    assert_match(/commit \h{7}, pushed/, out)
    assert_equal 2, git_out(bare, "rev-list", "--all", "--count").to_i
    pushed = git_out(bare, "log", "--all", "-1", "--name-only", "--format=").split("\n").reject(&:empty?)
    refute_empty pushed
    assert pushed.all? { |path| path.start_with?(".tallmadge-backup/") }, pushed.inspect
    assert_equal "unrelated.txt\n", git_out(clone, "diff", "--cached", "--name-only")
  end

  # 6. A failed push is reported, remembered, and retried.
  def test_push_failure_is_retried_on_the_next_run
    clone, bare, dir = dotfiles_clone
    capture_io { Backup.init(dir) }
    git(clone, "remote", "set-url", "origin", home("nonexistent.git"))
    capture_io { Tallmadge::Profiles.create(state, "work") }

    out, = capture_io { Backup.auto }
    assert_match(/committed but not pushed/, out)
    assert_equal true, backup_config["pushPending"]
    assert_equal 2, git_out(bare, "rev-list", "--all", "--count").to_i

    git(clone, "remote", "set-url", "origin", bare)
    capture_io { Backup.auto }
    refute backup_config.key?("pushPending")
    assert_equal 3, git_out(bare, "rev-list", "--all", "--count").to_i
  end

  # 7. Every successful command backs up; a broken backup never fails one.
  def test_cli_backs_up_after_each_command
    dir = home("bk")
    capture_io { Backup.init(dir) }

    capture_io { Tallmadge::CLI.start(%w[profile create work]) }
    assert_includes JSON.parse(File.read(File.join(dir, "state.json")))["profiles"].keys, "work"

    FileUtils.rm_rf(dir)
    out, = capture_io { Tallmadge::CLI.start(%w[profile create other]) }
    assert_match(/backup failed/, out)
    assert_includes state.profiles.keys, "other"
    refute Dir.exist?(dir), "a missing backup directory must not be recreated"
  end

  # 8. A wiped machine comes back from the backup alone.
  def test_restore_rebuilds_a_clean_machine
    dir = build_full_state
    plugin_ids = state.plugins.keys.sort
    work_plugins = state.profiles["work"]["plugins"]
    wipe_machine

    out, = capture_io { Backup.restore(from: dir, yes: true) }

    assert_store_link("skills", "hello")
    assert_store_link("skills", "gskill")
    assert_store_link("skills", "mine")
    assert_equal plugin_ids, state.plugins.keys.sort
    assert_equal work_plugins, state.profiles["work"]["plugins"]
    assert_equal "default", state.active_profile_name
    assert File.file?(agents("mcp.json"))
    assert_equal "<clpr:redacted>", profile_mcp["gh"]["env"]["TOKEN"]
    assert_equal "${HOME_TOKEN}", profile_mcp["gh"]["env"]["REF"]
    assert_match(/refill redacted values.*gh\.env\.TOKEN/, out)
    assert_equal dir, backup_config["dir"]
  end

  # 9. Restoring over live state keeps this machine's secrets.
  def test_restore_over_existing_state_keeps_secrets
    dir = build_full_state

    out, = capture_io { Backup.restore(from: dir, yes: true) }

    assert_equal "abc", profile_mcp["gh"]["env"]["TOKEN"]
    assert_equal "v", profile_mcp["hdr"]["headers"]["X-Key"]
    refute_match(/refill redacted values/, out)
    refute_empty Dir.glob(home(".tallmadge", "backups", "*-pre-restore", "state.json"))
    assert_store_link("skills", "hello")
    assert_store_link("skills", "gskill")
  end

  def test_restore_asks_before_replacing_state
    dir = build_full_state
    stdin = $stdin
    $stdin = StringIO.new("n\n")
    err = nil
    capture_io { err = assert_raises(Tallmadge::Error) { Backup.restore(from: dir) } }

    assert_match(/aborted/, err.message)
    assert_store_link("skills", "hello")
  ensure
    $stdin = stdin
  end

  # 10. A plugin whose source is gone is dropped cleanly and reported.
  def test_restore_reports_plugins_whose_source_is_gone
    dir = build_full_state
    wipe_machine
    FileUtils.rm_rf(@git_fixture)

    err = nil
    out, = capture_io { err = assert_raises(Tallmadge::Error) { Backup.restore(from: dir, yes: true) } }

    assert_match(/1 plugin\(s\) could not be restored/, err.message)
    assert_match(/gitplug: not restored/, out)
    refute state.plugins.key?("gitplug")
    state.profiles.each_value { |prof| refute prof["plugins"].key?("gitplug") }
    assert_store_link("skills", "hello")
    Dir.children(agents("skills")).each do |name|
      assert File.exist?(agents("skills", name)), "dangling link #{name}"
    end
  end

  # 11. init refuses directories it could damage.
  def test_init_guards
    assert_raises(Tallmadge::Error) { Backup.init(home(".tallmadge", "bk")) }
    assert_raises(Tallmadge::Error) { Backup.init(nil) }

    occupied = home("occupied")
    write File.join(occupied, "notes.txt"), "x"
    err = assert_raises(Tallmadge::Error) { Backup.init(occupied) }
    assert_match(/not empty/, err.message)
    assert_equal "x", File.read(File.join(occupied, "notes.txt"))

    existing = home("bk")
    capture_io { Backup.init(existing) }
    err = assert_raises(Tallmadge::Error) { Backup.init(existing) }
    assert_match(/clpr backup restore --from/, err.message)
    capture_io { Backup.init(existing, force: true) }
  end

  def test_restore_rejects_a_directory_that_is_not_a_backup
    dir = home("random")
    write File.join(dir, "state.json"), "{}"
    err = assert_raises(Tallmadge::Error) { Backup.restore(from: dir, yes: true) }
    assert_match(/is not a clpr backup/, err.message)

    write File.join(dir, "manifest.json"), '{"formatVersion": 99}'
    err = assert_raises(Tallmadge::Error) { Backup.restore(from: dir, yes: true) }
    assert_match(/newer than this clpr supports/, err.message)
  end

  # 12. `clpr update --apply` still reinstalls through the recorded source.
  def test_update_apply_reinstalls_and_keeps_active_components
    fixture = install_git_plugin
    activate_skill("gitplug", "gskill")
    write File.join(fixture, "skills", "second", "SKILL.md"), skill_md(name: "second")
    git(fixture, "add", "-A")
    git(fixture, "commit", "-m", "second skill")

    capture_io { Tallmadge::Updater.run(state, apply: true) }

    assert Dir.exist?(store("gitplug", "skills", "second"))
    assert_equal git_out(fixture, "rev-parse", "HEAD").strip, state.plugins["gitplug"]["source"]["sha"]
    assert state.profile_plugins.dig("gitplug", "components", "skills", "gskill", "active")
    assert_store_link("skills", "gskill")
  end
end
