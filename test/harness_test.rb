# frozen_string_literal: true

require_relative "test_helper"

class HarnessTest < Minitest::Test
  include TallmadgeTestHelpers

  def setup_harness_homes
    FileUtils.mkdir_p(home(".omp", "agent"))
    FileUtils.mkdir_p(home(".pi", "agent"))
  end

  def install_agent_plugin(id: "hp")
    dir = home("fixture", id)
    write File.join(dir, "agents", "worker", "agent.md"), "---\nname: worker\n---\nWork\n"
    write File.join(dir, "AGENTS.md"), "HP instructions"
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: id) }
    capture_io { Tallmadge::Activator.new(state).activate(id) }
  end

  def test_omp_creates_flat_agent_file_link
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Harness.link(state, "omp") }

    link = home(".omp", "agent", "agents", "worker.md")
    assert File.symlink?(link)
    assert_equal agents("agents", "worker", "agent.md"), File.readlink(link)
    assert state.harnesses.dig("omp", "links", link)
  end

  def test_omp_no_links_for_skills_or_agents_md
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Harness.link(state, "omp") }
    # omp reads ~/.agents/agents.md and ~/.agents/skills itself, so nothing
    # is copied into its own home for either.
    links = state.harnesses.dig("omp", "links").keys.select { |l| l.include?("#{File::SEPARATOR}.omp#{File::SEPARATOR}") }
    refute_empty links
    assert links.none? { |l| l.include?("skills") }
    assert links.none? { |l| l.downcase.end_with?("agents.md") }
  end

  def test_omp_bridges_mcp_beside_its_own_config
    setup_harness_homes
    own_config = '{"mcpServers":{"mine":{"command":"echo"}}}'
    write home(".omp", "agent", "mcp.json"), own_config
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "omp") }

    link = home(".omp", "agent", ".mcp.json")
    assert_equal agents("mcp.json"), File.readlink(link)
    assert_equal own_config, File.read(home(".omp", "agent", "mcp.json"))

    capture_io { Tallmadge::Activator.new(state).deactivate("fp") }
    refute File.symlink?(link)
  end

  def test_pi_creates_agents_md_link
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Harness.link(state, "pi") }
    link = home(".pi", "agent", "AGENTS.md")
    assert File.symlink?(link)
    assert_equal agents("agents.md"), File.readlink(link)
  end

  def test_pi_skips_when_agents_md_absent
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Activator.new(state).deactivate("hp") }
    refute File.exist?(agents("agents.md"))

    capture_io { Tallmadge::Harness.link(state, "pi") }
    refute File.symlink?(home(".pi", "agent", "AGENTS.md"))
    assert_empty state.harnesses.dig("pi", "links")
  end

  def test_conflict_skips_without_force_backs_up_with_force
    setup_harness_homes
    install_agent_plugin
    write home(".pi", "agent", "AGENTS.md"), "precious\n"

    out, = capture_io { Tallmadge::Harness.link(state, "pi") }
    assert_match(/skipping/, out)
    assert_equal "precious\n", File.read(home(".pi", "agent", "AGENTS.md"))

    capture_io { Tallmadge::Harness.link(state, "pi", force: true) }
    assert File.symlink?(home(".pi", "agent", "AGENTS.md"))
    backups = Dir.children(home(".tallmadge", "backups")).select { |b| b.end_with?("pi-AGENTS.md") }
    assert_equal 1, backups.size
    assert_equal "precious\n", File.read(File.join(home(".tallmadge", "backups"), backups.first))
  end

  def test_unlink_removes_only_recorded_links
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Harness.link(state, "omp") }
    write home(".omp", "agent", "agents", "foreign.md"), "not ours\n"

    capture_io { Tallmadge::Harness.unlink(state, "omp") }
    refute File.exist?(home(".omp", "agent", "agents", "worker.md"))
    assert File.exist?(home(".omp", "agent", "agents", "foreign.md"))
    assert_nil state.harnesses["omp"]
  end

  def test_auto_maintain_follows_activation_state
    setup_harness_homes
    install_agent_plugin
    capture_io { Tallmadge::Harness.link(state, "omp") }
    link = home(".omp", "agent", "agents", "worker.md")
    assert File.symlink?(link)

    capture_io { Tallmadge::Activator.new(state).deactivate("hp") }
    refute File.symlink?(link)

    capture_io { Tallmadge::Activator.new(state).activate("hp") }
    assert File.symlink?(link)
  end

  def install_skill_plugin(id: "sp")
    dir = home("fixture", id)
    write File.join(dir, "skills", "sp-skill", "SKILL.md"),
          skill_md(name: "sp-skill", description: "Skill plugin fixture")
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: id) }
    capture_io { Tallmadge::Activator.new(state).activate(id) }
  end

  def test_doctor_reports_activated_links_as_managed
    setup_harness_homes
    install_skill_plugin

    out, = capture_io { Tallmadge::Harness.doctor(state) }
    assert_match(/#{agents('skills', 'sp-skill')}: managed link/, out)
    refute_match(/orphan/, out)
  end

  def test_doctor_flags_store_symlinks_missing_from_state_as_orphans
    setup_harness_homes
    install_skill_plugin
    FileUtils.ln_s(store("sp", "skills", "sp-skill"), agents("skills", "ghost"))

    out, = capture_io { Tallmadge::Harness.doctor(state) }
    assert_match(/#{agents('skills', 'sp-skill')}: managed link/, out)
    assert_match(/#{agents('skills', 'ghost')}: .* \(orphan\)/, out)
  end

  def test_doctor_ignores_ds_store_files
    setup_harness_homes
    write agents(".DS_Store"), "junk"
    write agents("skills", ".DS_Store"), "junk"
    write agents("skills", "real.md"), "genuinely unmanaged"

    out, = capture_io { Tallmadge::Harness.doctor(state) }
    refute_match(/DS_Store/, out)
    assert_match(/#{agents('skills', 'real.md')}: not managed/, out)
  end

  def test_link_requires_installed_harness
    err = assert_raises(Tallmadge::Error) do
      capture_io { Tallmadge::Harness.link(state, "omp") }
    end
    assert_match(/does not appear to be installed/, err.message)
  end

  def test_link_rejects_unknown_harness
    err = assert_raises(Tallmadge::Error) do
      capture_io { Tallmadge::Harness.link(state, "emacs-doctor") }
    end
    assert_match(/unknown harness/, err.message)
  end

  # ---- adapters beyond omp/pi ---------------------------------------------

  # A plugin that exercises every bridgeable slot at once.
  def install_full_plugin(id: "fp")
    dir = home("fixture", id)
    write File.join(dir, "agents", "worker", "agent.md"), "---\nname: worker\n---\nWork\n"
    write File.join(dir, "skills", "fp-skill", "SKILL.md"),
          skill_md(name: "fp-skill", description: "Full plugin fixture")
    write File.join(dir, "AGENTS.md"), "FP instructions"
    write File.join(dir, "mcp.json"), '{"mcpServers":{"fp-srv":{"command":"echo"}}}'
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: id) }
    capture_io { Tallmadge::Activator.new(state).activate(id) }
  end

  def test_claude_bridges_instructions_skills_and_flat_agents
    FileUtils.mkdir_p(home(".claude"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "claude") }

    assert_equal agents("agents.md"), File.readlink(home(".claude", "CLAUDE.md"))
    assert_equal agents("skills", "fp-skill"), File.readlink(home(".claude", "skills", "fp-skill"))
    assert_equal agents("agents", "worker", "agent.md"),
                 File.readlink(home(".claude", "agents", "worker.md"))
  end

  def test_amp_bridges_only_instructions_because_skills_are_native
    FileUtils.mkdir_p(home(".config", "amp"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "amp") }

    links = state.harnesses.dig("amp", "links").keys
    assert_equal [home(".config", "amp", "AGENTS.md")], links
  end

  def test_zed_bridges_only_instructions_because_skills_are_native
    FileUtils.mkdir_p(home(".config", "zed"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "zed") }

    links = state.harnesses.dig("zed", "links").keys
    assert_equal [home(".config", "zed", "AGENTS.md")], links
    assert_equal agents("agents.md"), File.readlink(home(".config", "zed", "AGENTS.md"))
  end

  def test_kilo_bridges_instructions_and_agents_under_config_dir
    FileUtils.mkdir_p(home(".config", "kilo"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "kilo") }

    assert_equal agents("agents.md"), File.readlink(home(".config", "kilo", "AGENTS.md"))
    assert_equal agents("agents", "worker", "agent.md"),
                 File.readlink(home(".config", "kilo", "agent", "worker.md"))
  end

  def test_devin_bridges_agent_directories_and_mcp_config
    FileUtils.mkdir_p(home(".config", "devin"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "devin") }

    assert_equal agents("agents", "worker"),
                 File.readlink(home(".config", "devin", "agents", "worker"))
    assert_equal agents("mcp.json"), File.readlink(home(".config", "devin", "mcp_config.json"))
  end

  def test_copilot_agent_links_use_the_agent_md_suffix
    FileUtils.mkdir_p(home(".copilot"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "copilot") }

    assert File.symlink?(home(".copilot", "agents", "worker.agent.md"))
    assert_equal agents("agents.md"),
                 File.readlink(home(".copilot", "copilot-instructions.md"))
  end

  def test_cursor_bridges_mcp_but_not_instructions
    FileUtils.mkdir_p(home(".cursor"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "cursor") }

    assert_equal agents("mcp.json"), File.readlink(home(".cursor", "mcp.json"))
    links = state.harnesses.dig("cursor", "links").keys
    assert links.none? { |l| l.end_with?("AGENTS.md") }
  end

  def test_cline_makes_the_composed_instructions_readable_at_uppercase_path
    FileUtils.mkdir_p(home(".cline"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "cline") }

    # Cline stats ~/.agents/AGENTS.md literally; the composed file is
    # lowercase, so on a case-sensitive filesystem clpr adds the alias.
    assert File.exist?(agents("AGENTS.md"))
    assert_match(/managed by tallmadge/, File.read(agents("AGENTS.md")))
    if Tallmadge::Harness.case_sensitive_agents_home?
      assert_equal agents("agents.md"), File.readlink(agents("AGENTS.md"))
    else
      refute File.symlink?(agents("AGENTS.md"))
    end
  end

  def test_cline_skills_are_native_and_mcp_is_bridged
    FileUtils.mkdir_p(home(".cline"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "cline") }

    links = state.harnesses.dig("cline", "links").keys
    assert links.none? { |l| l.include?("#{File::SEPARATOR}.cline#{File::SEPARATOR}skills") }
    assert_equal agents("mcp.json"),
                 File.readlink(home(".cline", "data", "settings", "cline_mcp_settings.json"))
  end

  def test_unlink_keeps_a_target_another_harness_still_expects
    skip "alias only exists on a case-sensitive filesystem" unless
      Tallmadge::Harness.case_sensitive_agents_home?

    FileUtils.mkdir_p(home(".cline"))
    FileUtils.mkdir_p(home(".omp", "agent"))
    install_full_plugin
    capture_io { Tallmadge::Harness.link(state, "cline") }
    capture_io { Tallmadge::Harness.link(state, "omp") }

    capture_io { Tallmadge::Harness.unlink(state, "omp") }
    assert File.symlink?(agents("AGENTS.md")), "cline still needs the uppercase alias"

    capture_io { Tallmadge::Harness.unlink(state, "cline") }
    refute File.symlink?(agents("AGENTS.md"))
  end

  def test_env_var_relocates_a_harness_home
    relocated = home("xdg", "codex")
    FileUtils.mkdir_p(relocated)
    install_full_plugin

    with_env("CODEX_HOME" => relocated) do
      capture_io { Tallmadge::Harness.link(state, "codex") }
      assert_equal agents("agents.md"), File.readlink(File.join(relocated, "AGENTS.md"))
    end
    refute File.exist?(home(".codex", "AGENTS.md"))
  end

  def test_link_all_covers_every_detected_harness
    FileUtils.mkdir_p(home(".claude"))
    FileUtils.mkdir_p(home(".gemini"))
    install_full_plugin

    capture_io { Tallmadge::Harness.link(state) }
    assert_equal agents("agents.md"), File.readlink(home(".gemini", "GEMINI.md"))
    assert File.symlink?(home(".claude", "CLAUDE.md"))
  end

  def with_env(vars)
    previous = vars.keys.to_h { |key| [key, ENV[key]] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| ENV[key] = value }
  end

  def test_codex_bridges_hooks_json_only_while_hooks_are_composed
    FileUtils.mkdir_p(home(".codex"))
    dir = home("fixture", "hk")
    write File.join(dir, "hooks", "hooks.json"),
          JSON.generate("hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => "echo" }] }] })
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: "hk") }
    capture_io { Tallmadge::Activator.new(state).activate("hk") }
    capture_io { Tallmadge::Harness.link(state, "codex") }

    link = home(".codex", "hooks.json")
    assert_equal agents("hooks.json"), File.readlink(link)

    capture_io { Tallmadge::Activator.new(state).deactivate("hk") }
    refute File.symlink?(link)
  end

  # ---- per-harness integrations --------------------------------------------

  def hooks_json(command)
    JSON.generate("hooks" => { "Stop" => [{ "hooks" => [{ "type" => "command", "command" => command }] }] })
  end

  def install_variant_plugin
    dir = home("fixture", "vp")
    write File.join(dir, ".claude-plugin", "plugin.json"), '{"name":"vp"}'
    write File.join(dir, "skills", "s1", "SKILL.md"), skill_md(name: "s1")
    write File.join(dir, "agents", "a1", "agent.md"), "---\nname: a1\n---\nWork\n"
    write File.join(dir, "hooks", "hooks.json"), hooks_json("claude-cmd")
    write File.join(dir, "codex", "hooks.json"), hooks_json("codex-cmd ${CLAUDE_PLUGIN_ROOT}")
    write File.join(dir, "copilot", "hooks.json"), '{"version":1,"hooks":{}}'
    write File.join(dir, "omp", "extensions", "vp.ts"), "export default function () {}"
    write File.join(dir, "opencode", "vp.ts"), "export default function () {}"
    write File.join(dir, ".tallmadge-plugin", "plugin.json"), JSON.generate("integrations" => {
      "claude" => ".", "codex" => "./codex/hooks.json", "copilot" => "./copilot/hooks.json",
      "omp" => ["./omp/extensions/vp.ts"], "opencode" => ["./opencode/vp.ts"]
    })
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: "vp") }
  end

  def install_generic_hooks_plugin
    dir = home("fixture", "hk")
    write File.join(dir, "hooks", "hooks.json"), hooks_json("generic-cmd")
    capture_io { Tallmadge::Installer.new(state).install_path(dir, as: "hk") }
  end

  def activate(id, only: nil)
    capture_io { Tallmadge::Activator.new(state).activate(id, only: only) }
  end

  def deactivate(id, only: nil)
    capture_io { Tallmadge::Activator.new(state).deactivate(id, only: only) }
  end

  def link(harness_id)
    capture_io { Tallmadge::Harness.link(state, harness_id) }
  end

  def test_file_integrations_link_into_each_harness_slot
    %w[.omp .copilot .config/opencode].each { |dir| FileUtils.mkdir_p(home(dir)) }
    install_variant_plugin
    activate("vp")
    %w[omp copilot opencode].each { |id| link(id) }

    extension = home(".omp", "agent", "extensions", "vp.ts")
    assert_equal store("vp", "omp", "extensions", "vp.ts"), File.readlink(extension)
    assert_equal store("vp", "copilot", "hooks.json"),
                 File.readlink(home(".copilot", "hooks", "vp-hooks.json"))
    assert_equal store("vp", "opencode", "vp.ts"),
                 File.readlink(home(".config", "opencode", "plugins", "vp.ts"))

    deactivate("vp", only: [["integrations", "omp"]])
    refute File.symlink?(extension)
    assert File.symlink?(agents("skills", "s1"))
    assert File.symlink?(home(".copilot", "hooks", "vp-hooks.json"))
  end

  def test_claude_loads_an_integrated_plugin_whole_instead_of_by_component
    FileUtils.mkdir_p(home(".claude"))
    install_variant_plugin
    activate("vp")
    link("claude")

    assert_equal store("vp"), File.readlink(home(".claude", "skills", "vp"))
    refute File.exist?(home(".claude", "skills", "s1"))
    refute File.exist?(home(".claude", "agents", "a1.md"))

    deactivate("vp", only: [["integrations", "claude"]])
    refute File.symlink?(home(".claude", "skills", "vp"))
    assert File.exist?(home(".claude", "skills", "s1"))
    assert File.exist?(home(".claude", "agents", "a1.md"))
  end

  def test_codex_receives_its_own_hooks_not_the_claude_ones
    FileUtils.mkdir_p(home(".codex"))
    install_variant_plugin
    activate("vp")
    link("codex")

    hooks = home(".codex", "hooks.json")
    assert_equal home(".tallmadge", "composed", "codex-hooks.json"), File.readlink(hooks)
    assert_includes File.read(hooks), "codex-cmd #{store('vp')}"
    refute_includes File.read(hooks), "claude-cmd"
    refute File.exist?(agents("hooks.json"))
  end

  # The link's source moves between the shared and the Codex-only file.
  def test_codex_hooks_link_follows_integrations_coming_and_going
    FileUtils.mkdir_p(home(".codex"))
    install_variant_plugin
    install_generic_hooks_plugin
    hooks = home(".codex", "hooks.json")
    activate("hk")
    link("codex")
    assert_equal agents("hooks.json"), File.readlink(hooks)

    activate("vp")
    assert_includes File.read(hooks), "generic-cmd"
    assert_includes File.read(hooks), "codex-cmd"

    deactivate("vp")
    assert_equal agents("hooks.json"), File.readlink(hooks)
    refute_includes File.read(hooks), "codex-cmd"
  end

  def test_integrations_leave_an_unlinked_harness_alone
    FileUtils.mkdir_p(home(".omp"))
    install_variant_plugin
    activate("vp")
    assert_empty Dir.children(home(".omp"))
  end

  def test_codex_does_not_bridge_unmanaged_hooks_json
    FileUtils.mkdir_p(home(".codex"))
    write agents("hooks.json"), '{"hooks":{}}'
    capture_io { Tallmadge::Harness.link(state, "codex") }
    refute File.exist?(home(".codex", "hooks.json"))
  end
end
